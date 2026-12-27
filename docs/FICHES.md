# Lancer des tests avec une fiche

Le [guide des agents](../AGENTS.md) est aussi disponible avec `omnitest --guide`,
depuis un nouveau projet ou depuis un projet déjà enregistré.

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
| `omnitest list --json` | Affiche les projets actifs sans relancer la découverte. |
| `omnitest list --all` | Affiche aussi les emplacements secondaires et leurs diagnostics. |
| `omnitest projects --all --json` | Actualise l’inventaire physique et indique le motif d’exclusion dans `inventory_role`. |

Le suffixe initial est `work`, sans distinction de casse. Un dossier suffixé contenant un
seul dépôt et son checkout désignent normalement un même projet. Les dépôts sans suffixe
sont également reconnus. Une installation, un changement de suffixes ou un déplacement ne
supprime pas l’historique. Relancer `discover` après un changement sur disque.

`discover`, `run` sans nom et `update --all` traitent un seul checkout par origine
Git. Les URL SSH et HTTPS d’un même dépôt GitHub sont équivalentes. Les propriétaires
différents, les dépôts locaux indépendants et les projets portant un nom voisin
restent distincts. Un checkout prêt est prioritaire, puis un enregistrement explicite
et un nom correspondant au dépôt. Un worktree lié, un ancien chemin absent, un
dépôt nu ou une copie détachée découverte automatiquement restent consultables
avec `--all`. Cette option de diagnostic ne les ajoute pas aux synchronisations.

Les anciens noms doublés peuvent être abrégés en l’absence d’ambiguïté. Le champ
`registered_as` de `list --json` permet de retrouver le profil et les journaux
associés au checkout. Les numéros terminés sur les autres copies de la même
origine sont pris en compte. Les exécutions restent consultables par leur ID.

`omnitest config exemple` affiche le chemin, les paramètres spécifiques, les numéros,
les périodes de validité, les erreurs de lecture et les exécutions déjà indexées.
Définir un paramètre avec `omnitest config exemple card_branch qualification`.
Utiliser `unset` comme valeur pour le retirer. Les paramètres de projet acceptés sont
`card`, `card_branch`, `version`, `test_dir`, `results_branch`, `environment`, `command`,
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

**Une seule information qui distingue le test suffit.** Un fichier `omnicard.json`
peut contenir uniquement `{"number": 7}`. Omnitest complète les réglages à partir de
la configuration du projet et de la détection automatique. Le numéro peut aussi
figurer dans le nom du fichier, par exemple `testcard-7.json` contenant `{}`.
En Markdown, une ligne `Numéro du test = 7` suffit.

Sans numéro, préciser une version, une date, un environnement, une commande, un
dossier de test ou un fournisseur. Le numéro implicite reste **1** pour conserver
l'index des fiches existantes. Pour distinguer plusieurs tests du même projet et
les lancer dans l'ordre, leur donner des numéros différents. Deux projets distincts
peuvent employer les mêmes numéros.

Une fiche sans numéro qui ne contient que le nom du projet, une clé ou des options
de contrôle est signalée dans `omnitest config NOM`. Les autres fiches valides
restent exécutables. Pour migrer une ancienne fiche `omnicard.json` contenant
uniquement `{}`, écrire `{"number": 1}` pour conserver son historique.

Le [modèle Markdown](../examples/testcard.md) utilise les libellés français et des cases à cocher.
Les lignes acceptent `=` ou `:` comme séparateur.

| Champ JSON | Rôle |
|---|---|
| `project` | Vérifie le nom enregistré, sans distinction de casse. |
| `number` | Entier. Par défaut, numéro du fichier, puis 1 en l’absence de numéro. |
| `recipe` | Nom de recette intégrée ou objet JSON. Déclenche le parcours avec confirmation. |
| `budget_usd` | Plafond positif en USD, avec six décimales au maximum. Nécessite une recette. |
| `branch` ou `branche` | Nom exact de la branche à tester, par exemple `feature/essai`. Incompatible avec `version` dans une même fiche. |
| `version` | Branche, tag ou SHA Git précis, y compris pour une recette. Sans `branch` ni `version`, priorité à `main`. |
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

### Tester une branche

À partir de la version 0.7.0, les projets nouveaux et déjà enregistrés suivent
les mêmes règles pour les fiches ordinaires et les recettes.

| Choix dans la fiche | Révision et emplacement |
|---|---|
| Aucune branche, version ou destination de test | Omnitest actualise les références et extrait `origin/main` dans une copie détachée sous `Omnitest/projects/<projet>/`. À défaut de `main`, il demande à `origin` sa branche par défaut. |
| `branch` ou `version` sans `test_dir` | Omnitest récupère la révision indiquée et l’extrait dans le même espace de test isolé. Si la révision est introuvable, la fiche échoue avant le lancement. |
| Fiche ordinaire avec `test_dir: true` | Le test utilise directement le dossier enregistré et son état local. Une version ou une branche explicite doit correspondre au commit déjà extrait. |
| Fiche ordinaire avec un chemin `test_dir` | Omnitest installe la révision dans ce dossier s’il est vide. Un contenu existant incompatible est conservé et signalé. |

Une installation de test utilise les fichiers de la révision choisie, y compris
les déclarations de dépendances. Une nouvelle session ordinaire obtient son propre
sous-dossier. Une recette utilise `plan-<numéro>-<commit>` et peut réutiliser cette
copie propre pour le même plan. Les anciennes copies restent disponibles pour
les reprises. Les changements non publiés ne sont pas inclus dans le test distant.

Pour GitHub et les origines Git locales, `run` effectue un `fetch` et laisse le
checkout enregistré sur sa branche et son commit. Les tags distants sont récupérés
séparément des tags locaux. Un SHA complet absent peut être demandé au serveur
si celui-ci l’autorise. En cas d’échec de la synchronisation, Omnitest signale
l’erreur. Les commandes `update NOM` et `discover` conservent leurs propres règles
d’avance rapide.

Un dépôt Git uniquement local utilise sa branche `main` si elle existe, puis la
branche désignée par `HEAD`. Hors ligne, une fiche ordinaire peut aussi utiliser
les références distantes en cache. Un dossier sans Git est copié localement.
Une recette avec confirmation exige une révision Git.

Une seule inscription suffit pour toutes les branches du projet. Par exemple,
dans la branche `omnicards`, créer `omnicard-42.json` avec le contenu suivant.

```json
{"number": 42, "branch": "feature/essai", "command": ["python3", "-m", "pytest"]}
```

- `card_branch` configure l’emplacement des fiches. Dans `omnitest config atlas`,
  le champ `branch` de la liste des fiches indique cette provenance.
- `branch` dans la fiche choisit le code à tester. `config`, `status --json`
  et le rapport indiquent `test_branch`. Les résultats contiennent aussi
  `source_sha`, le commit effectivement testé.
- `results_branch` choisit où publier les résultats. Le laisser vide pour
  conserver la destination habituelle d’Omnitest.

En ligne, Omnitest cherche d’abord la référence actualisée de la branche sur
`origin` pour GitHub ou une origine locale, puis la branche locale. Hors ligne,
il privilégie la branche locale et accepte une référence distante déjà disponible.
Un tag du même nom ne peut pas remplacer la branche. Si elle est introuvable,
la fiche est signalée et son numéro reste disponible pour un nouvel essai.

Par défaut, Omnitest extrait le commit dans une copie détachée, sans créer de
branche de travail ni changer de branche dans le dépôt principal. Les répertoires
de test choisis par une fiche sont exclus de la découverte automatique. Un
enregistrement explicite indépendant reste prioritaire. Pour tester une autre
branche, réserver un autre numéro dans le même projet.

Une recette conserve la référence choisie et son commit dans le reçu du plan.
Omnitest les vérifie de nouveau avant le lancement. Les fiches avec recette
réservent le choix de l’environnement au programme de campagne. Pour les fiches
ordinaires, les chemins relatifs restent dans le projet. Un chemin absolu se
définit dans une fiche locale ou dans le paramétrage local du projet.

Omnitest sait installer les dépendances Nimble, lancer `nimble test`, compiler les fichiers
de tests Nim et créer un environnement Python `.venv` avec les fichiers `requirements.txt`
et `requirements-test.txt` présents. Le mode pytest automatique collecte les cas et les
exécute séparément. `unittest` utilise `discover`. Les commandes explicites sont lancées
directement, sans interprétation des redirections, variables ou opérateurs du shell.
Pour piloter les étapes d’un script opaque, les déclarer séparément dans `commands`.
Omnitest ne peut constater que le code de sortie renvoyé par chaque programme.

### Diagnostic de fin de processus (tous projets)

Toute commande de test peut joindre une indication publique contrôlée à son
échec. Pour les recettes approuvées, le code 2 reste classé
`plan_runner_refused`; un code 2 ordinaire conserve sa classification.
Les autres sorties non nulles peuvent également fournir ce diagnostic.

Le protocole accepte deux dernières lignes, la première facultative (JSON V2),
la seconde compatible V1 :

```text
OMNITEST_DIAGNOSTIC_V2={"code":"credential_file_unreadable","phase":"credentials","authorization":"verified","ledger":"verified","reserved_posts":0,"credentials":"rejected","availability":"not_checked"}
OMNITEST_DIAGNOSTIC_V1=credential_file_unreadable
```

Le code est issu de `RunnerDiagnosticCodes` ; la phase de
`RunnerDiagnosticPhases`. Les autres champs sont facultatifs : états contrôlés
(`verified`, `configured`, `rejected`, `unverified`, `not_checked`), nombre
de réservations (entier non négatif, uniquement avec ledger vérifié), HTTP
(100–599). Les valeurs inconnues, les chaînes libres, les clés, les chemins
et les logs bruts sont exclus. Un compteur absent signifie inconnu, non zéro.
Omnitest ne certifie pas ces déclarations du programme : ils s'ajoutent à son
propre code de sortie, signal et durée. Le reçu durable fige le diagnostic,
que la projection valide de nouveau dans `report.json`, `report.md`,
`junit.xml` et dans `errorcard.json` lorsque cette fiche est produite.
Les anciens rapports restent inchangés. Un programme qui n'émet aucune ligne
conserve les diagnostics d'exécution ordinaires.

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

Une fiche `independent` autorisée et sans prédécesseur incomplet démarre
sans attendre la préparation ni la confirmation des fiches suivantes. Tant
qu'une cohorte isolée indépendante est active, `omnitest run PROJET --latest`
peut présenter une nouvelle fiche indépendante de numéro supérieur, avec sa
propre approbation. Une fiche ordinaire ou une exécution à reprendre conserve
sa priorité de sécurité et interdit cette admission. Voir [les deux capacités](PARALLELISM.md).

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

## Campagnes avec approbation

Une préparation déjà enregistrée peut être reprise depuis un autre terminal,
sans refaire la préparation :

```bash
omnitest resume PROJET NUMERO --approve
omnitest resume PROJET NUMERO --cancel
```

Utiliser le numéro seul uniquement si le plan est unique parmi les projets.
L'attente interactive ne conserve plus les verrous projet/worker. La reprise
approbatrice passe par la même validation de l'empreinte, du budget, de la
source et de la fiche générée que `--approve-plan SHA256`. L'annulation est
réservée aux plans jamais soumis ; elle conserve leurs fichiers et interdit
leur soumission ultérieure sans nouvelle préparation. Une fiche publiée
peut être préparée de nouveau lors d'un nouveau `run` interactif, sans
réutiliser le dossier annulé. Pour un ancien lanceur orphelin qui détient
encore les deux verrous, `omnitest unlock PROJET NUMERO` inspecte les
propriétaires noyau. La récupération exige ensuite un PID explicitement
confirmé avec `--terminate-pid PID`, et refuse les campagnes soumises,
les processus non vérifiables ou les enfants actifs. Elle ne vaut jamais
approbation financière. Les campagnes déjà soumises conservent leur
parcours historique `resume ID`, `stop ID` et, lorsque permis, `abandon ID`.


Pour des essais payants ou une opération qui exige une validation humaine, une recette
sépare la préparation locale du lancement. `omnitest plan NOM` conserve sa fonction de
consultation des manifestes. `omnitest prepare NOM` exécute du code du projet et peut
compiler le banc d'essai. Utiliser uniquement des scripts et des recettes de confiance.
Omnitest réduit l'environnement transmis aux scripts. Ils conservent les droits de
l'utilisateur sur la machine et le réseau.

### Exemple C05g avec NimAgentLibrary

Utiliser un dépôt enregistré dont la révision à tester contient les scripts
du [guide C05g](https://github.com/ThomasValbret/NimAgentLibrary/blob/main/docs/qa/catalogue_comparison.md).
Conserver intact le dépôt d'une campagne historique en cours. Si besoin, enregistrer une
copie distincte sous un autre alias et remplacer `nimagent` par cet alias. C05g demande
notamment Nim 2.4 ou plus récent, Python 3, Git, un compilateur C et OpenSSL.

La branche `omnicards` de NimAgentLibrary fournit la [fiche 501](../examples/c05g/omnicard.json).

```json
{"number": 501, "recipe": "c05g", "budget_usd": 3}
```

```bash
omnitest run nimagent
```

Omnitest récupère la fiche sur `omnicards` et prépare `origin/main` dans la copie
de test, même si le dossier de développement est modifié ou a divergé. L’option
`--latest` sélectionne le numéro éligible le plus élevé, sans modifier la révision
choisie. Les protections des campagnes à reprendre et des opérateurs historiques
restent actives.
La [recette C05g](../examples/c05g.plan.json) fixe une répétition et 2 048 jetons de
catalogue. La préparation utilise un fournisseur simulé. Le plafond de 3 USD est
modifiable. La fiche seule ne vaut jamais autorisation.

Omnitest affiche notamment la révision Git, le dossier de test, l'empreinte SHA-256, le chemin du plan,
les fournisseurs et le plafond. Vérifier le détail dans le fichier `plan.json`.
À la question `Autoriser les tests payants de ce plan ? [oui/N]`, répondre `oui`
pour lancer les tests. Entrée ou `non` conserve le plan sans engager l'exécution.
Une même commande peut alors le présenter à nouveau. Si la fiche, le budget ou la
révision change après un refus, Omnitest prépare un nouveau plan et garde les
fichiers du précédent. Une modification pendant la confirmation bloque le lancement.
Une fiche déjà exécutée conserve son numéro dans l'index du projet.

Un arrêt (`omnitest stop ID`) interrompt l'exécution mais conserve le droit de
reprendre exactement le plan approuvé. Tant que ce plan est reprenable, certains
réglages du projet et le passage à une nouvelle recette restent bloqués.

Pour **renoncer définitivement à la reprise**, attendre que `omnitest status ID
--json` indique `interrupted` et `complete: true`, puis exécuter :

```bash
omnitest abandon ID
```

Utiliser l'identifiant exact du run, pas le nom du projet. La commande exige la
libération des verrous contrôleur/travailleur et refuse les tentatives non
réconciliées. Elle conserve le statut interrompu, enregistre `abandoned: true`
et `execution_complete: true`, conserve les fichiers, scelle le rapport et
retire le numéro de fiche de l'éligibilité normale. Aucun test ni appel au
fournisseur n'est relancé. Une publication interrompue reste réessayable avec
`omnitest publish ID`. Cette décision ne rembourse pas les réservations déjà
consommées et n'accorde aucun nouveau budget. Les campagnes natives ne sont pas
prises en charge par cette commande : leur clôture doit suivre le contrat de
leur adaptateur.

La confirmation nécessite un terminal et un projet explicite. Le service, une commande
globale `run`, un flux redirigé, `--offline` ou `--json` ne confirment aucune recette.
Les fiches ordinaires restent disponibles. `--latest` conserve la confirmation si la
fiche choisie contient une recette. `--no-publish` garde les rapports sur la machine.

Pour personnaliser le budget, enregistrer une copie de la fiche dans un dossier privé
et utiliser `omnitest config nimagent card /chemin/prive/omnicard-501.json`. La fiche
locale a priorité sur celle du même numéro publiée dans Git. Retirer cette sélection avec
`omnitest config nimagent card unset`. Pour utiliser l'exemple fourni sans branche de fiches,
`omnitest config nimagent card c05g` sélectionne le modèle fourni avec Omnitest.
La commande `omnitest config nimagent key_file /chemin/prive/.yek` indique le fichier de
clés. Par défaut, le réglage général `secrets_file` s'applique. Une fiche distante ne
peut pas choisir le chemin local des clés.

Depuis un autre terminal, suivre la session avec `omnitest view nimagent --follow`.
Le programme C05g lit sa rubrique NimAgent dans le fichier de clés privé et applique
son propre plafond. Omnitest ne lui substitue aucun fournisseur. Un plafond faible peut
interrompre les essais avant la fin. Le résultat de la campagne et la qualité des réponses
des modèles sont deux mesures distinctes.

La fiche d'exécution est produite en mémoire et transmise au moteur tmux habituel.
La commande courte `omnitest NOM` reste réservée au manifeste.

Conserver le dossier privé `$OMNITEST_HOME/plans/NOM/NUMERO/`, le dépôt et la copie de test au même endroit.
La réponse de `config NOM` associe l'empreinte à l'état et à l'identifiant d'exécution.
Dans `plans`, les champs `source_ref`, `source_sha` et `test_dir` permettent de
vérifier la référence, le commit et le dossier qui serviront au lancement.
Après une interruption, utiliser `omnitest resume ID --wait` si le programme prend en charge
la reprise. C05g vérifie ses reçus et son registre avant de continuer. Une seconde approbation
du même plan est refusée. Les rapports Omnitest contiennent l'empreinte et la révision.
Les données détaillées de C05g restent dans `output`, notamment `catalogue-comparison.json`
et `summary.json` après exécution.

### Préparation séparée

Pour préparer un plan sans le lancer, les commandes de la version 0.4 restent disponibles.
La préparation manuelle sans fiche continue à utiliser le checkout enregistré,
qui doit être propre. Les reçus créés dans ce dossier restent liés à leur chemin.
Choisir une seule méthode de préparation pour une campagne.

```bash
omnitest prepare nimagent --recipe c05g --budget-usd 3
omnitest config nimagent
```

Omnitest choisit un numéro libre, ou accepte `--number N`. Pour spécifier le fichier
de clés de cette préparation, ajouter `--key-file CHEMIN`. Après avoir vérifié le plan,
la commande `omnitest run nimagent --approve-plan EMPREINTE_SHA256 --wait` autorise
explicitement le lancement par les 64 caractères de son empreinte.

### Adapter la recette à un projet

Pour inclure tous les paramètres dans une seule fiche, placer l'objet de recette
directement dans `recipe`. Le projet doit fournir le programme indiqué.

```json
{
  "number": 12,
  "recipe": {
    "runner": "qa/bench.py",
    "budget_required": true,
    "parameters": {"repetitions": 2}
  },
  "budget_usd": 1.25
}
```

Une fiche avec recette peut préciser le projet, le numéro, la fenêtre de dates et
le chemin local des clés. Les autres paramètres d'exécution sont définis par la
recette. La répétition automatique est interdite. En Markdown, les champs
`Recette = c05g` et `Budget USD = 3` sont aussi reconnus.

Pour `prepare NOM`, placer l'objet de recette seul dans un fichier versionné
`.omnitest-plan.json` à la racine du dépôt ou fournir `--recipe ./essai.json`.

Le programme doit être suivi par Git. Omnitest utilise Python 3 pour un fichier `.py`
et lance directement les autres exécutables. Les arguments sont transmis séparément,
sans interpréteur de commandes. Seul `runner` est obligatoire.

| Champ | Rôle |
|---|---|
| `runner` | Programme du projet, en chemin relatif au dépôt. |
| `parameters` | Options publiques. Un entier, une chaîne ou une liste de chaînes produit `--nom valeur …`. Réserver ce champ aux valeurs non secrètes. |
| `budget_required` | Si vrai, impose `--budget-usd` positif avec au plus six décimales. |
| `key_file` | Si vrai, transmet uniquement le chemin du fichier de clés au générateur et au programme lors du lancement. |
| `providers` | Noms des fournisseurs que la fiche générée doit déclarer. Le programme charge ses propres identifiants. |
| `required_model_parallelism` | Grant déclaré de travailleurs modèles (entier 1–64), distinct de la capacité tests. Une recette modèle prend un seul créneau test. Le programme respecte le grant ; plafond local et global vérifiés. |
| `required_parallelism` | Ancienne déclaration : largeur minimale ordinaire sans fournisseurs ; avec fournisseurs, grant modèles rétrocompatible. Ne pas combiner les deux déclarations. |
| `generator` | Programme facultatif du projet qui émet une fiche JSON sur sa sortie standard. |
| `settings_args` | Avec un générateur, liste des options supplémentaires dont les valeurs sont figées dans `plan.settings`, par exemple `["models"]`. Un tiret dans le nom correspond à un souligné dans le champ JSON. |
| `recipe_kit` | Optionnel : Omnitest dépose son kit Python figé dans le dossier du plan avant préparation. Le plan doit déclarer `recipe_kit_sha256` et le runner vérifier cette empreinte ainsi que les artefacts avant toute exécution. Voir [le contrat](RECIPE_KIT.md). |
| `resumable` | Activer uniquement si le programme sait vérifier les opérations déjà engagées et éviter les doubles dépenses. Valeur initiale `false`. |
| `independent` | Opt-in pour une recette intégrée à une fiche sur copie Git détachée distincte ; exige une déclaration explicite de largeur (`required_model_parallelism` ou `required_parallelism`), qui devient le grant exact de cette fiche dans le pool approprié. Les fiches consécutives ainsi approuvées peuvent s’exécuter simultanément dans les deux limites globales. Voir [PARALLELISM.md](PARALLELISM.md). |

Voir [les deux capacités indépendantes et la migration](PARALLELISM.md).

1. `prepare` appelle le programme avec `--prepare --output DIR`, le plafond éventuel
   et les paramètres. Cette phase doit rester locale. Le programme écrit dans `DIR/plan.json`
   un objet JSON de 8 Mio maximum avec `source_sha` ou `sdk_sha` égal à la révision Git.
   Si un plafond est fourni, `budget_usd_micros` indique le même montant en millionièmes
   de dollar. La liste `jobs` et l'entier `max_posts` permettent de résumer le volume prévu.
   Si le préparateur échoue avant de produire un plan validé, Omnitest conserve
   sa sortie capturée (bornée à 8 Mio) dans un journal privé
   `output-preparation.log` et une fiche de diagnostic
   `output-preparation.json`, à côté du dossier de tentative. Une nouvelle
   tentative utilise un nom unique. Seules les catégories diagnostiques
   reconnues sont affichées ; le journal brut n'est jamais publié et aucun
   lancement ni autorisation n'est créé.
2. L'empreinte est le SHA-256 du JSON canonique calculé en Python avec
   `json.dumps(plan, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()`.
   Elle est vérifiée avant et après génération, puis à l'exécution. Le programme doit
   contrôler à son tour le plan et ses artefacts avant toute opération payante.
3. Après approbation, la commande attendue est le même programme avec
   `--live --output DIR --authorize-plan SHA`, les paramètres et, si demandés,
   `--key-file CHEMIN` et `--budget-usd MONTANT`. Sans générateur, Omnitest construit
   cette fiche directement. Sinon il appelle le générateur avec
   `--output DIR --authorize-plan SHA --number N` et le chemin de clés éventuel.
   La fiche doit cibler le même numéro et la même révision, avec `test_dir: true`,
   `environment: "system"`, une seule entrée dans `commands` et aucune répétition automatique.
   Les options doivent correspondre à la recette et aux champs déclarés du plan.
4. Le programme gère le plafond réel, les reçus et la confidentialité de ses sorties.
   Il renvoie 0 si l'exécution est qualifiée, 1 si elle échoue, 2 s'il refuse de démarrer.
   Ne jamais écrire de secret dans une recette, un plan ou les sorties du programme.
