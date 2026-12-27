<img src="https://raw.githubusercontent.com/ThomasValbret/ThomasValbret/4230ac3aebfb220a2c186a7b709fa870a9024b19/images/Omnitest.webp" width="100%" alt="Banc de mesure et oscilloscope">

# Omnitest

[Premier test](#installation-et-premier-test) · [Reprise](#reprendre-une-autorisation-interrompue) · [Supervision](#reprise-et-supervision)

**Des campagnes de tests Nim et Python, lancées en une commande et reprises après interruption.**

Omnitest est un programme Nim pour Linux. Une fiche `omnicard` ou `testcard` décrit les tests
d’un projet Git ou d’un dossier local. **`omnitest run`** récupère les fiches des projets
enregistrés, prépare les tests, les exécute sous tmux et publie leurs résultats.
Les campagnes existantes avec manifeste `.omnitest.json` restent disponibles.

**[Guide des agents](AGENTS.md)** · [Guide des fiches](docs/FICHES.md) · [Fiche minimale](examples/omnicard-7.json) · [Exemple JSON](examples/omnicard.json) · [Exemple Markdown](examples/testcard.md)

## Agents cloud

Le [guide commun](AGENTS.md) couvre les projets nouveaux et existants. Depuis
la version 0.5.1, `omnitest --guide` et `omnitest --guide --json` le rendent
accessible hors ligne, même depuis un dossier sans dépôt Git. Ces commandes
n'ouvrent aucun profil et ne modifient aucun projet.

### Consigne à copier

> Pour tout projet nouveau ou existant, avant de créer une fiche ou de préparer,
> lancer ou reprendre des tests avec Omnitest, lis `omnitest --guide` ou
> https://github.com/ThomasValbret/Omnitest/blob/main/AGENTS.md.
> Respecte les consignes du projet et préserve ses fiches, son historique et ses clés.
> Si le guide est inaccessible, signale-le. Laisse à l'opérateur la confirmation
> de toute exécution payante.

### Où placer cette consigne

- **Codex** — Pour tous les projets du compte, ajouter la consigne dans
  **Settings → Personalization → Custom instructions → Codex**. Un agent lancé
  dans un autre dépôt ne lit pas automatiquement le fichier de ce dépôt.
- **GitHub Copilot Chat** — Les [instructions personnelles](https://docs.github.com/en/copilot/how-tos/copilot-on-github/customize-copilot/add-custom-instructions/add-personal-instructions)
  se règlent depuis l'avatar dans Copilot Chat sur GitHub. Elles s'appliquent aux
  conversations sur le site.
- **GitHub Copilot cloud agent** — Les propriétaires d'une organisation équipée
  de Copilot Business ou Enterprise peuvent ouvrir **Settings → Copilot → Custom
  instructions** dans l'organisation. Pour les dépôts personnels, consulter les
  [consignes prises en charge](https://docs.github.com/en/copilot/reference/custom-instructions-support).
  Sans consigne partagée, fournir le lien du guide dans la tâche de l'agent.

La publication du guide dans Omnitest ne modifie aucun réglage de compte.

## Installation et premier test

Sous Linux avec `/proc`, prévoir Git, un compilateur C, Nim 2.x, SQLite et OpenSSL.
Les fiches et les campagnes natives utilisent tmux 3.2 ou ultérieur.
Les tests du projet utilisent Python 3 et pytest. La CI vérifie les architectures x86_64 et ARM64
avec Nim 2.4.2.

Depuis le répertoire où vous souhaitez regrouper vos projets, utiliser les commandes suivantes.

```bash
git clone https://github.com/ThomasValbret/Omnitest.git
cd Omnitest
bash install.sh
export PATH="$HOME/.local/bin:$PATH"

omnitest init exemple
cp examples/omnicard.json ../exemplework/
omnitest run exemple --wait
omnitest view exemple
```

L’installateur compile `bin/omnitest`, crée le lien `~/.local/bin/omnitest` et enregistre
les projets présents dans **le dossier parent d’Omnitest**, quel que soit son nom. Il ne
lance aucun test. Il remplace le binaire atomiquement, conserve l’historique et les profils
et laisse les fichiers du shell intacts. Pour les autres emplacements, voir `bash install.sh --help`.

## Mettre Omnitest à jour

Depuis n’importe quel répertoire, exécuter **`omnitest update`**. La commande utilise le
clone qui a servi à l’installation, même avec un `--prefix` distinct. Conserver ce clone,
Git, Nim et le compilateur C. La variable `NIM` permet de choisir un autre compilateur Nim.

| Commande | Effet |
|---|---|
| `omnitest update --check` | Actualise la référence distante et vérifie si une mise à jour est disponible. La branche locale et le binaire restent inchangés. |
| `omnitest update` | Compile la révision distante dans un dossier temporaire, vérifie `--version`, avance la branche locale puis remplace le binaire atomiquement. |
| `omnitest update --check --json` | Renvoie notamment `status` (`available` ou `up_to_date`), la branche et le commit cible. |

Omnitest suit la branche distante configurée dans Git. À défaut, il cherche la branche
du même nom sur `origin`. Il réutilise les accès Git et GitHub existants. Utiliser un dépôt
de confiance, car la compilation exécute du code provenant de cette branche.

Une modification locale de fichier suivi, une branche divergente ou une erreur de
compilation bloque la mise à jour. Omnitest conserve alors l’exécutable en place.
Les paramètres, les profils, les projets enregistrés, les fiches et l’historique sont
préservés.

Depuis la version 0.7.2, sous Linux, un contrôleur actif continue de lancer les
tests suivants avec son propre exécutable après une mise à jour. Cela couvre les
fiches tmux, les tests détachés et la réservation de ressources. Les nouvelles
invocations du CLI utilisent le binaire installé. Redémarrer un service permanent
au moment souhaité pour charger la nouvelle version.

Pour la première mise à jour depuis une version antérieure à 0.7.2, attendre la
fin des campagnes actives (`omnitest ps`). Un remplacement du binaire ne corrige
pas les contrôleurs déjà lancés avec une ancienne version.

Si `omnitest --help` ne mentionne pas encore `update`, il faut d’abord compiler une fois
une révision qui contient la commande. Pour une installation standard, depuis le clone Omnitest,
la procédure suivante conserve le lien existant et laisse les réglages intacts.

```bash
git pull --ff-only &&
  nim c -d:release --path:src -o:bin/omnitest.new src/omnitest.nim &&
  bin/omnitest.new --version &&
  mv -fT bin/omnitest.new bin/omnitest
```

## Mettre à jour les projets enregistrés

| Commande | Effet |
|---|---|
| `omnitest update nimagent --check` | Récupère les références distantes et vérifie si la branche peut avancer. |
| `omnitest update nimagent` | Met à jour la branche enregistrée de NimAgentLibrary depuis `origin`. |
| `omnitest update --all` | Traite les projets enregistrés, sauf l'installation d'Omnitest. |
| `omnitest discover` | Recherche aussi les nouveaux projets et actualise les dépôts classiques compatibles. |

Les commandes de mise à jour des projets acceptent `--check` et `--json`. Elles ne
lancent aucun test. Seuls GitHub et les dépôts Git locaux configurés comme origine
sont synchronisés. Les dossiers sans origine restent locaux. Toute avance doit être
possible sans créer de commit de fusion. En cas de divergence, de changements locaux
à préserver ou de campagne active, Omnitest conserve le dossier et affiche le motif.
Avec `--all`, les autres projets continuent et le code de sortie vaut 2 en cas de blocage.

## Reprendre une autorisation interrompue

Le plan préparé est durable, mais son attente de consentement ne doit immobiliser
ni le projet ni les workers. Une fois la question financière affichée, les
verrous système sont libérés. Depuis un autre terminal :

```bash
omnitest config nimagent
omnitest resume nimagent 542 --approve
# ou, pour annuler seulement cette préparation :
omnitest resume nimagent 542 --cancel
```

Le numéro seul est accepté s'il identifie un unique plan enregistré. En cas de
doute, préciser le projet. L'approbation reprend le reçu existant sans
préparation ni changement de plafond, et revalide l'empreinte, la révision,
les ressources et la fiche générée. `--approve-plan SHA256` reste disponible
pour une autorisation explicitement liée à l'empreinte. Une soumission déjà
enregistrée ne peut pas être approuvée ou annulée une deuxième fois par ce
parcours : utiliser son ID d'exécution.

`--cancel` conserve le plan et ses preuves, enregistre l'annulation, sans
créer d'exécution ni marquer la fiche terminée. Un nouveau `run` interactif
sur une fiche publiée peut préparer une nouvelle tentative distincte.
Une ancienne réponse interactive ne peut pas approuver une préparation
annulée ou remplacée. Les changements de file ou de configuration pendant
l'attente exigent une reprise explicite.

Après mise à jour, les reçus historiques restent utilisables. Si un ancien
processus garde effectivement le verrou en attendant `oui/N`, même après
déconnexion SSH, diagnostiquer le détenteur sans le modifier :

```bash
omnitest unlock nimagent 542
# Après vérification du PID indiqué par ce diagnostic :
omnitest unlock nimagent 542 --terminate-pid PID
omnitest resume nimagent 542 --approve
```

Le diagnostic confronte les inodes des deux fichiers flock aux propriétaires
du noyau. Il exige un plan intact, jamais soumis, sans campagne active,
un même lanceur de cette installation, et aucun enfant actif. La seconde
commande demande un PID explicite ; sous Linux avec pidfd et Python 3.9+
elle arrête ce seul processus, après l’avoir figé et avoir revérifié le
registre. Elle ne signale jamais un groupe, ne lance pas de test et ne
supprime aucun fichier. Si le propriétaire est inconnu, non vérifiable ou
actif, le déverrouillage est refusé. Un arrêt précédent par Ctrl+C reste
possible dans le terminal d’origine. Ne jamais effacer les fichiers .lock :
cela ne libère pas un verrou flock détenu.

## Gérer les projets et les fiches

```bash
omnitest init https://github.com/org/Exemple.git --parent /mnt/projets
omnitest set suffixes work,lab
omnitest set add_suffix essais
omnitest discover
omnitest list
omnitest config exemple
omnitest run
omnitest ps
omnitest view all --follow
```

Avec les réglages initiaux, le clone ci-dessus se trouve sous `/mnt/projets/exemplework/Exemple/`.
Le premier suffixe configuré sert aux créations. Tous les suffixes sont reconnus sans distinction
de casse. Les dépôts Git sont découverts même sans suffixe. Un dossier suffixé vide peut donc
être enregistré avant la création du projet.

`discover` actualise les références et applique une avance rapide aux branches classiques
propres lorsqu’elle est possible. `projects` ou `discover --offline` se limitent à l’inventaire
local. `list` consulte le registre existant. `config NOM` indique les réglages spécifiques,
les fiches, leur validité et leurs éventuelles erreurs.

Une fiche peut contenir uniquement `{"number": 7}`. Omnitest applique les réglages
du projet et détecte les tests. Une commande ou une version seule convient aussi.
Sans numéro dans la fiche ni dans le nom du fichier, l'index conserve le numéro 1.
Pour conserver l'historique d'une ancienne fiche vide, y inscrire `{"number": 1}`.
Les [campagnes avec approbation](docs/FICHES.md#campagnes-avec-approbation) sont facultatives.

Depuis la version 0.7.0, les fiches ordinaires et les recettes utilisent **`main`
dans une copie isolée** par défaut. Si `main` est absente, Omnitest suit la branche
par défaut du dépôt. `branch` ou `version` dans la fiche sélectionne une autre révision.
Sans `test_dir`, Omnitest récupère le commit et prépare les dépendances dans
`Omnitest/projects/<projet>/`. Les fichiers et les commits locaux non publiés du
checkout enregistré restent à leur place. Pour un projet sans Git, Omnitest copie les
sources locales. [Détails et exceptions](docs/FICHES.md#tester-une-branche).

`run` traite les fiches dans l’ordre numérique par projet. Les numéros terminés sont ignorés
sauf si `redo` est activé. `stop_on_error` vaut `false` par défaut, afin de poursuivre les
tests indépendants. Les résultats incluent les échecs. Quand aucun test ne réussit,
Omnitest joint une fiche `errorcard.json` aux rapports. Consulter le [guide des fiches](docs/FICHES.md)
pour les dates, les clés API, le choix du dossier et les branches de publication.

## Lancer une campagne avec confirmation

À partir de la version 0.5.0, une [fiche](examples/c05g/omnicard.json) peut indiquer
une recette et un plafond. La fiche C05g de NimAgentLibrary se trouve sur la branche
[`omnicards`](https://github.com/ThomasValbret/NimAgentLibrary/blob/omnicards/omnicard-501.json).

```json
{"number": 501, "recipe": "c05g", "budget_usd": 3}
```

Dans un terminal, avec NimAgentLibrary enregistré sous `nimagent`, lancer

```bash
omnitest run nimagent
```

La fiche 501 ne précise aucune branche. Omnitest la lit sur `omnicards` et prépare
le plan à partir de `origin/main` dans sa copie de test. Même si la branche locale
a divergé, `run` ne tente aucune fusion. `--latest` limite le choix à la fiche de
plus grand numéro éligible. La sélection du code à tester reste identique.
C05g compile le banc et effectue des contrôles locaux sans appel payant. Vérifier la
révision, les modèles, les limites, le plafond de **3 USD** et l’empreinte affichés.
Répondre **oui** pour autoriser le lancement de ce plan sous tmux. Appuyer sur Entrée
annule le lancement et conserve le plan. Pour suivre la sortie, utiliser
`omnitest view nimagent --follow`. Ajouter `--wait` à `run` pour attendre le résultat.

Le programme du projet reste responsable du plafond réel et du registre des dépenses.
Conserver toute copie occupée par une campagne historique dans son état initial.
La commande courte `omnitest nimagent` utilise le manifeste historique.
Le [guide des recettes](docs/FICHES.md#campagnes-avec-approbation) décrit les fiches
locales, la préparation séparée, les clés et la reprise.

## Découverte et manifestes de campagne

Les exemples ci-dessous utilisent `/home/work` comme racine personnalisée. Pour un
projet avec manifeste, la commande courte `omnitest NOM` conserve le fonctionnement
des campagnes v1 et natives v2. Leurs réglages de publication restent indépendants
de la branche choisie par une fiche numérotée.

### Passer de la version 0.2.0 à la version 0.3.0

Conserver le même répertoire d’état (`OMNITEST_HOME` si vous l’avez personnalisé).
Au premier accès, Omnitest ajoute l’index des fiches à la base existante. Les profils,
les alias et les campagnes précédentes restent disponibles. La configuration se règle
toujours avec `setup`. Par exemple, pour choisir une racine et un dépôt central de rapports,
utiliser la commande suivante.

```bash
omnitest setup --root /home/work \
  --results-repo https://github.com/proprietaire/rapports.git \
  --results-branch results
```

| Besoin | Commande |
|---|---|
| Exécuter les fiches numérotées des projets enregistrés | `omnitest run` |
| Préparer la recette du projet, puis examiner le plan | `omnitest prepare NOM` puis `omnitest config NOM` |
| Approuver et démarrer un plan précis | `omnitest run NOM --approve-plan EMPREINTE_SHA256` |
| Reprendre le plan préparé d’une fiche | `omnitest resume NOM NUMERO --approve` |
| Annuler une préparation jamais soumise | `omnitest resume NOM NUMERO --cancel` |
| Reprendre la campagne en attente d’un projet, sinon lancer ses fiches ou, à défaut, son manifeste | `omnitest run NOM` |
| Utiliser le manifeste même si le projet contient des fiches | `omnitest NOM` |
| Sélectionner une suite classique ou une campagne native | `omnitest run NOM --suite ID` ou `omnitest run NOM --campaign ID` |
| Consulter une exécution précise, même après d’autres tests du projet | `omnitest logs ID` ou `omnitest report ID` |
| Afficher toutes les sorties | `omnitest view all` |

Une fiche terminée laisse disponible la reprise d’une campagne précédente. Pour
reprendre une exécution particulière, utiliser `omnitest resume ID --wait`.

### Trouver un dépôt existant

Le parcours s'arrête à la racine d'un checkout : les sous-modules et les dépôts imbriqués dans
ses dépendances ne deviennent pas d'autres projets. Les répertoires techniques, notamment
`.sec`, sont exclus. Un lien vers un checkout déjà situé sous une racine configurée est
dédupliqué ; les liens vers des arbres extérieurs ne sont pas explorés automatiquement.
Les dossiers sans Git ni suffixe sont traversés sans être enregistrés. Le service effectue aussi cette découverte périodiquement.

Pour corriger la racine d'une installation qui regardait encore dans `~/work` :

```bash
omnitest discover --root /home/work
omnitest projects
```

`--root` sur `discover` ou `projects` mémorise la racine pour les commandes suivantes et le service.

Pour un projet nouveau ou déjà situé ailleurs :

```bash
omnitest add https://github.com/proprietaire/projet.git --name projet
omnitest register /chemin/vers/depot --name projet
omnitest init projet
```

`add` clone une seule fois dans la racine configurée. `register` utilise le checkout existant.
`init NOM` recherche un dépôt existant avant de créer un dossier. Pour un dépôt Git
retrouvé, il propose un manifeste de départ pour Nimble, pytest ou uv. Relire et
committer cette fiche avant une campagne synchronisée avec GitHub. Les conventions détectées
ne remplacent pas la connaissance des commandes et prérequis propres au projet.

### Un projet par dépôt

Depuis la version 0.6.0, `discover`, `projects` et `list` affichent un projet par
dépôt. Après une mise à jour, lancer `omnitest discover --offline` pour recalculer la
liste à partir des dossiers existants. `omnitest list --all` permet ensuite de
retrouver les anciens chemins, worktrees, copies et diagnostics.

Par exemple, si le dépôt principal se trouve dans
`NimAgentLibraryWork/NimAgentLibrary`, ses worktrees de campagne n’ajoutent
aucune ligne au projet `nimagentlibrary`. Le sélecteur `nimagent` fonctionne aussi.
Pour tester une branche, placer une fiche comme celle-ci dans le dépôt principal,
son dossier parent configuré ou la branche `omnicards` du projet.

```json
{"number": 42, "branch": "feature/essai"}
```

`omnitest run nimagent` traite les fiches éligibles par numéro. La fiche 42 teste le
commit de `feature/essai` dans une copie détachée. Le dépôt principal conserve sa
branche et ses modifications locales. Utiliser un numéro libre pour chaque nouvel
essai, y compris si plusieurs fiches visent des branches différentes.
[Choix des branches et des dossiers de test](docs/FICHES.md#tester-une-branche).

Le manifeste peut fournir le nom d’un nouveau projet. À défaut, Omnitest
reprend le nom du dossier de projet et retire le suffixe configuré si ce dossier
contient le dépôt. Les collisions entre projets distincts reçoivent des suffixes
stables. Les sélecteurs acceptent les chemins et ignorent la casse. En cas
d’ambiguïté, indiquer le nom enregistré exact ou le chemin du checkout.

Un déplacement reconnu par l’identité physique du dossier et de ses métadonnées
Git conserve l’alias et le profil. Pour un autre clone, le nom court affiché
peut différer de l’identifiant enregistré (`registered_as` en JSON). Les profils,
réglages et historiques restent associés à leurs identifiants d’origine.

## Utilisation quotidienne des manifestes

```bash
omnitest nimagent
omnitest status nimagent
omnitest logs nimagent --follow
omnitest resume nimagent --wait
```

Pour une fiche classique v1, la commande courte lance une nouvelle campagne ou retrouve
la dernière campagne inachevée. Pour une campagne native v2, elle retrouve la demande
versionnée par son `request_id`, y compris si celle-ci est déjà terminée : aucun nouvel
essai payant n'est alors soumis.
L'exécution est détachée du terminal. `--wait` attend le résultat sans rendre le test dépendant
de la connexion SSH. Une nouvelle campagne est explicitement demandée avec `--new`.

| Commande | Fonction |
|---|---|
| `omnitest projet --wait` | Attendre la fin et retourner le statut des tests |
| `omnitest projet --new` | Nouvelle campagne classique ; une demande native existante ne peut pas être dupliquée |
| `omnitest projet --offline` | Tester explicitement le checkout local sans synchronisation distante |
| `omnitest projet --suite identifiant` | Sélectionner une suite ou une unité avec ses prérequis transitifs |
| `omnitest projet --campaign identifiant` | Sélectionner un lot natif v2, par défaut celui de la fiche |
| `omnitest projet --no-publish` | Exécuter sans publication pour cette campagne |
| `omnitest plan projet` | Examiner le plan local sans exécuter les tests |
| `omnitest doctor projet` | Diagnostiquer dépôt, fiche, variables, exécutables et versions |
| `omnitest doctor` | Inventorier les problèmes des projets sans exécuter leurs commandes de vérification |
| `omnitest stop projet` | Arrêter l'exécution active et conserver l'état |
| `omnitest attach projet` | Rejoindre la session tmux vérifiée d'une campagne native |
| `omnitest resume identifiant-campagne` | Reprendre une campagne précise |
| `omnitest report projet` | Produire ou retrouver les rapports locaux |
| `omnitest publish --pending` | Réessayer les publications en attente |
| `omnitest clean projet` | Nettoyer uniquement les sorties déclarées, lorsque le projet est libre |

Les codes de sortie sont 0 pour une campagne réussie, 1 pour un échec des tests, 2 pour un
blocage ou une erreur d'utilisation. Sans `--wait`, 0 confirme la soumission, pas la réussite
des tests. `--state /chemin` ou `OMNITEST_HOME` choisit un état distinct.

`status --json` sans sélecteur renvoie un tableau JSON, même s'il est vide. Les raisons d'un
blocage ou d'un échec de tentative sont affichées dans `status`, même lorsque le programme
n'a pas pu démarrer et que son journal est vide. `logs --follow` reste attaché à la campagne
initialement sélectionnée si une nouvelle campagne est créée entre-temps.

## Campagne native NimAgent

La version 0.2 ajoute le protocole `omnitest-native-campaign/1` et un backend tmux
réel. La fiche de NimAgent choisit le lot `context` ; son propre runner conserve
l'autorité sur le plan, les preuves offline, chaque POST, les réservations et le
budget. Les reprises conservent la même campagne et son checkout opérateur historique.

Il faut la version NimAgent contenant `scripts/qa/omnitest_native.py` et sa fiche
v2, ainsi que le correctif d'allocation de la PR #203. Après mise à jour des deux
projets, l'initialisation **unique** des références connues de ce VPS est :

```bash
omnitest native configure nimagent --context-parent /root/.local/state/nimagent/campaigns/live-e14d995a336d-637c77f4a098
omnitest doctor nimagent
omnitest plan nimagent
omnitest nimagent
```

Le chemin du parent est propre à cette installation. La configuration ne lit pas
les clés et ne dépense rien. Elle mémorise la portée déjà approuvée : contexte,
120 secondes, deux répétitions, au plus 384 POST physiques et l'allocation nommée
`openai-eur5-2026-12-13`. Le runner vérifie le ledger, l'héritage et l'unicité de
cette allocation. Un successeur existant doit être adopté, jamais remplacé.

Après déconnexion, `omnitest nimagent` retrouve cette même demande. `plan`,
`status`, `report` et `publish` n'effectuent aucune inférence. Un `stop` volontaire
reste en pause jusqu'à `resume`. Le service ne soumet pas un plan encore jamais lancé.

Le résultat distingue **exécution, validité du banc, résultats des modèles, budget
et publication**. Pour le pilote natif, le code 0 de `--wait` indique une exécution
qualifiée ; des modèles peuvent néanmoins avoir échoué, avec leurs compteurs conservés.
Les logs affichés sont une observation structurée ; les logs privés ne sont pas publiés.

NimAgent publie son bundle sur `qa/live-campaigns`. Omnitest publie sa synthèse sur
`results` et les reçus de transport séparément, sans modifier le rapport scellé.
`--no-publish` désactive les deux destinations ; la préférence locale `auto_publish`
est également respectée. Une panne de publication ne relance aucun essai.

Le [contrat des campagnes natives](docs/NATIVE_CAMPAIGNS.md) décrit les références
locales, capacités, états, migrations, limites et recettes. Les quatre exemples
validés sont [argv](examples/argv.omnitest.json), [Nim](examples/nim.omnitest.json),
[pytest](examples/python.omnitest.json) et [NimAgent](examples/nimagent.omnitest.json).

## Exécuter un projet de calcul pendant une campagne modèles

À partir de 0.7.1, les ressources ordinaires et les travailleurs modèles
ont des plafonds distincts dans le même état local :

```sh
omnitest set max_parallelism 4
omnitest set max_model_parallelism 10
omnitest config nimagent model_parallelism 10
omnitest config nimml parallelism 1
```

Une recette modèles occupe un seul créneau de test et son grant modèles,
donc les dix travailleurs NimAgent ne monopolisent plus les quatre
créneaux de test. Respecter les campagnes déjà exécutées avec l'ancien
binaire et les autorisations de plans. Les anciennes fiches à fournisseurs
et `required_parallelism` restent compatibles. Voir [le contrat](docs/PARALLELISM.md).

## Diagnostics et situations incomplètes

```bash
omnitest projects
omnitest env check nimagent
omnitest doctor nimagent
omnitest doctor
```

`omnitest projects --all` détaille aussi les chemins absents, les dépôts nus,
les worktrees cassés et les copies secondaires. Aucun dossier, profil ou
historique de campagne n’est supprimé. Une erreur de confiance Git reste visible
sur le projet concerné. Vérifier le propriétaire du dossier avant toute action.
Omnitest ne modifie pas les règles de confiance de Git.

`doctor projet` collecte les problèmes indépendants dans un même rapport JSON. Il vérifie
les exécutables déclarés, en plus des contraintes de version. Une préparation peut créer
un exécutable local encore absent : le rapport décrit son état actuel, sans exécuter la
préparation ni les tests. `doctor` sans argument produit un inventaire de l'ensemble des
projets, sans lancer leurs commandes de vérification de version.

Une fiche manquante n'empêche pas de consulter les noms des clés avec `env check` ; le rapport
indique alors `requirements_checked: false`. Une fiche existante mais invalide est signalée
et reste inchangée. `init` est réexécutable si la fiche existante est valide ; il ne l'écrase pas.
Une campagne exige toujours une fiche valide et des prérequis satisfaits.

Les configurations anciennes ou partielles reçoivent les champs manquants par défaut en
mémoire, tout en conservant les réglages explicites et les champs inconnus. Une configuration
invalide ou une ligne de registre corrompue est signalée sans effacer ni réinitialiser les données.
Une erreur réelle d'accès à un verrou se distingue d'un verrou occupé. Si un résultat durable
existe mais est endommagé, la reprise est bloquée et la preuve est conservée ; le test n'est
pas rejoué automatiquement comme si son résultat avait disparu.

Les protections Git restent actives. Un dépôt sans commit doit recevoir son premier commit ;
un checkout détaché avec un commit peut être testé explicitement avec `--offline`. Une erreur
de confiance ou de permissions demande une correction de ce dépôt ; Omnitest ne modifie pas
automatiquement la configuration globale `safe.directory`.

## Fiche `.omnitest.json`

Le format est strict et versionné : une faute de nom de champ, un cycle, une dépendance inconnue
ou un chemin de nettoyage dangereux sont refusés. `omnitest.json` est accepté comme nom alternatif.

Exemple minimal :

```json
{
  "schema_version": 1,
  "name": "monprojet",
  "environment": {
    "required": ["API_TOKEN"],
    "map": {"API_TOKEN": "MONPROJET_API_TOKEN"}
  },
  "tests": [
    {
      "id": "unitaires",
      "argv": ["python3", "-m", "pytest", "tests"],
      "timeout_seconds": 300
    }
  ],
  "cleanup": {"paths": [".omnitest-tmp"]}
}
```

Cette commande pytest constitue une seule unité de reprise. Pour une reprise par cas, employer
l'adaptateur décrit ci-dessous. Des exemples complets sont fournis dans
[`examples/python.omnitest.json`](examples/python.omnitest.json),
[`examples/nim.omnitest.json`](examples/nim.omnitest.json) et
[`examples/mixed.omnitest.json`](examples/mixed.omnitest.json).

### Préparations et tests

`prepare` et `tests` contiennent des unités avec `id`, `argv`, `cwd`, `depends_on`,
`timeout_seconds`, `max_attempts`, `replayable`, `optional` et `description`.
Les commandes utilisent un tableau d'arguments ; elles ne sont pas interprétées par un shell.
Un shell reste possible lorsqu'il est explicitement le programme déclaré dans `argv`.

Les préparations s'exécutent d'abord. Par défaut, les tests et suites dépendent de toutes les
préparations ; `depends_on: []` déclare leur indépendance. Les identifiants de suites peuvent
être utilisés comme dépendances. Les suites sont découvertes après les préparations, avant
l'exécution des tests : une collecte qui a besoin de fichiers générés doit dépendre d'une préparation.

Le cache des préparations est **opt-in** : `cache_inputs` nomme des fichiers d'entrée exacts,
et `cache_outputs` les sorties qui doivent encore exister. Une entrée, la commande, le profil,
les versions déclarées ou l'exécutable modifiés invalident le cache. Une sortie absente déclenche
une nouvelle préparation. La réutilisation est visible dans les résultats. Les résultats des
tests eux-mêmes ne sont jamais réutilisés entre deux campagnes.

Les chemins d'entrée et de sortie du cache sont relatifs à la racine du dépôt, même lorsque
`cwd` désigne un sous-répertoire. Les fichiers de verrouillage doivent être versionnés ; les
préparations ne doivent pas réécrire les sources pendant la campagne.

### Suites Nim et pytest

Une suite `adapter: "nim"` accepte `paths`, `compiler`, `flags`, `cwd` et les mêmes règles de
dépendances et de reprise. Chaque fichier devient une unité compilation/exécution. Les binaires
et le cache de compilation de l'adaptateur restent dans l'état de la campagne, hors du checkout.

Une suite `adapter: "pytest"` accepte `argv` (par défaut `python3 -m pytest`), `paths`,
`granularity: "case"` ou `"file"`, et `collection_timeout_seconds`. Un petit plugin Python
embarqué collecte des identifiants structurés, y compris les paramètres. Chaque unité est
exécutée séparément. Choisir `file` lorsqu'il faut conserver les fixtures à cette granularité.
Une collecte vide ou invalide est un blocage, pas une campagne verte.

Une commande générique comme `nimble test` ou `pytest` demeure une unité opaque. Omnitest ne
prétend pas reprendre à l'intérieur d'une commande qui ne fournit pas cette granularité.

`toolchains` peut fixer une version, par exemple `{"nim":"2.4","python":"3.12"}`, ou une
commande de vérification spécifique : `{"python":{"argv":[".venv/bin/python","--version"],
"version":"3.12"}}`. Les versions sont vérifiées après préparation. `3.12` accepte les
versions `3.12.x` ; ce champ n'est pas une expression de contraintes semver arbitraire.

## Clés et environnement par projet

### Lecture automatique de `/home/work/.sec/.yek`

Omnitest lit ce fichier lors de la vérification de l'environnement et de l'exécution des tests.
Il utilise les sections existantes, sans importer leurs valeurs dans les profils locaux.
Exemple de structure, avec des valeurs fictives :

```ini
[NimAgentLibrary]
OPENAI_API_KEY=cle-fictive-du-projet-nimagent
OLLAMA_API_KEY=autre-cle-fictive-du-projet-nimagent

[monprojet]
OPENAI_API_KEY=cle-fictive-du-projet-monprojet
OLLAMA_API_KEY=autre-cle-fictive-du-projet-monprojet
```

La section est choisie à partir du **nom enregistré localement**, visible dans `omnitest projects`.
La casse des noms de section est ignorée. La seule équivalence supplémentaire est
**`nimagent` ↔ `nimagentlibrary`**. Une fiche distante ne peut pas choisir la section d'un
autre projet. Les noms des variables sont normalisés en majuscules.

Toutes les variables de la section choisie sont disponibles pour les processus de ce projet,
y compris sans déclaration `required`. Elles prennent priorité sur les valeurs du profil local,
du terminal et de `environment.values`. Les correspondances `environment.map` peuvent utiliser
les noms présents dans cette section. Les autres sections ne sont pas transmises aux tests.
Déclarer les variables indispensables dans `environment.required` permet de bloquer une
campagne lorsqu'une clé est absente ou vide.

```bash
omnitest env check nimagent
omnitest nimagent
```

`env check` affiche les noms disponibles, les variables requises manquantes et l'état de la
source (`matched`, `unmatched`, `missing` ou `disabled`), jamais les valeurs. Il n'est pas
nécessaire d'exporter ces clés dans le terminal ni d'utiliser `env import` pour ce fichier.
La fiche, lorsqu'elle existe, précise les variables requises. Sans fiche, la consultation reste
possible et signale que les exigences du projet ne sont pas encore vérifiables.

Le chemin par défaut fonctionne aussi avec une configuration créée avant cette fonctionnalité.
Pour choisir un autre fichier ou désactiver cette source :

```bash
omnitest setup --secrets-file /chemin/vers/.yek
omnitest setup --secrets-file ""
```

Les lignes vides et les commentaires occupant une ligne entière, commençant par `#` ou `;`,
sont acceptés. Une paire de guillemets simples ou doubles autour d'une valeur est facultative.
Les valeurs restent littérales : aucune interpolation ni exécution shell. Les sections en
double, y compris `[nimagent]` et `[nimagentlibrary]` ensemble, et les variables en double après
normalisation sont refusées. Une erreur de syntaxe dans le fichier entier bloque sa lecture ;
le diagnostic donne le numéro de ligne et la règle violée sans reproduire son contenu.
Omnitest lit ce fichier sans le réécrire ni changer ses permissions.

### Profils importés depuis le terminal

```bash
omnitest env import monprojet --declared
omnitest env check monprojet
```

L'import lit les variables requises, les correspondances `map` et les variables `inherit`
explicitement déclarées. Il conserve aussi la base d'exécution connue, notamment `PATH`,
`HOME`, la langue et le répertoire temporaire, pour pouvoir reprendre depuis un service.
Il ne copie pas l'ensemble des variables du terminal.

Les valeurs importées du terminal sont conservées dans `profiles/<projet>.json`, avec des permissions privées.
Chaque projet a son propre profil. Une fiche distante ne peut pas sélectionner le profil d'un
autre projet. Les valeurs sont transmises uniquement aux processus concernés ; les identifiants
de publication Git ne sont pas hérités par défaut. `environment.values` est destiné aux
paramètres non secrets versionnés, et `environment.inherit` à une liste explicite de noms.

Un service déjà lancé ne récupère pas les nouveaux exports d'un terminal. Réimporter le profil
lorsque ses valeurs changent. Le fichier `.yek` est relu automatiquement, sans réimport.

### Reprise et confidentialité

Une campagne conserve une empreinte de son environnement effectif, sans copier les valeurs
du fichier `.yek` dans son état. Si une valeur du projet change, la reprise de cette campagne
est bloquée : lancer une nouvelle campagne avec `omnitest <projet> --new`, ou rétablir les
conditions d'origine. Une modification des valeurs d'une autre section n'affecte pas cette empreinte.

Les rapports publiés excluent les commandes, les variables et les journaux bruts. Les valeurs
secrètes connues sont masquées dans les textes sélectionnés. Les fichiers de journaux locaux
sont privés mais peuvent contenir ce que le programme testé a écrit, y compris des secrets :
le masquage de `omnitest logs` ne transforme pas ces fichiers en journaux expurgés.
Après une rotation des secrets, `omnitest logs` refuse d'afficher les journaux d'une ancienne
campagne dont les valeurs ne peuvent plus être masquées. Les empreintes restent locales et
ne sont pas incluses dans les rapports publiés.

## Profondeur de preuve

Le rapport de synthèse reste le comportement par défaut. Si le projet
produit explicitement des preuves publiables, sélectionner localement
`omnitest config projet proof_depth 2` (diagnostic détaillé)
ou `omnitest config projet proof_depth 3` (maximum publiable).
Voir le [contrat des producteurs et les limites](docs/PROOF_DEPTH.md).

## Git, nettoyage et résultats des campagnes avec manifeste

Avant une nouvelle campagne en ligne, Omnitest résout la branche distante en un SHA, tente de
lire uniquement sa fiche sur GitHub, puis actualise le même checkout par avance rapide.
La fiche est vérifiée contre le commit. Les modifications suivies ou indexées et les collisions
avec des fichiers locaux empêchent cette mise à jour. Aucun reset destructif ou stash implicite
n'est utilisé. `source.branch`, s'il est renseigné, doit correspondre à la branche enregistrée.

Pendant les tests, réserver le checkout à la campagne. Les verrous coordonnent les instances
d'Omnitest ; ils ne verrouillent pas un éditeur ou une commande Git extérieure. Une dérive
détectée des sources interrompt la campagne. Une empreinte ne prouve pas l'absence de toute
modification transitoire entre deux contrôles.

`cleanup.paths` nomme des sorties **non suivies**, par chemins exacts. La liste est validée avant
toute suppression. Les fichiers suivis, les sous-modules, les fiches et les chemins avec
traversées ou liens symboliques sont protégés. `workspace.ignore_paths` peut désigner des
sorties conservées, par exemple `.venv`, exclues de l'empreinte lorsqu'elles ne sont pas suivies.
Les fichiers suivis restent toujours contrôlés. Les autres fichiers ignorés par Git ne sont
pas inclus dans l'empreinte des fichiers non suivis.

Chaque campagne publie `report.json`, `report.md` et `junit.xml` sous `runs/<identifiant>/`
sur la branche centrale `results`. Les rapports identifient le dépôt source, son commit,
l'hôte, le profil sans ses valeurs, les versions déclarées et les résultats des unités.
Un rapport sur un ancien commit ne valide pas la nouvelle tête du dépôt.

La publication emploie un index Git temporaire et une référence technique hors de `refs/heads`.
Elle ne change ni la branche, ni les fichiers, ni l'index du checkout source. La branche de
résultats doit déjà exister. Les droits Git habituels (SSH ou gestionnaire d'identifiants)
sont nécessaires ; Omnitest ne contourne pas les protections du dépôt.

Les résultats résolus sont scellés localement. Un push échoué reste en attente et ne relance
aucun test. Une réponse de push perdue est réconciliée par l'identifiant et le contenu du
rapport. Un contenu différent sous le même identifiant est refusé.

## Reprise et supervision

L'état par défaut est `~/.local/state/omnitest/` : SQLite, profils, campagnes, journaux et file
de publication. Il survit au nettoyage des sorties du projet. Les transitions SQLite utilisent
WAL et `synchronous=FULL` ; les résultats des workers sont écrits et synchronisés atomiquement.

Un crash de test conserve un statut d'échec et permet aux unités indépendantes de continuer.
Une dépendance en échec bloque ses descendants. La reprise reconnaît un worker vivant ou son
résultat déjà enregistré avant d'envisager une nouvelle tentative. Un échec suivi d'une réussite
reste visible ; il ne rend pas silencieusement la campagne verte.

`max_attempts` vaut 1 par défaut. Une tentative inconnue après interruption n'est rejouée que si
`replayable` et le budget le permettent. Les tests ayant des effets externes doivent être
configurés en conséquence : aucune base locale ne garantit exactement un appel distant après
une interruption au mauvais moment.

Pour la reprise automatique des campagnes soumises et la découverte continue, sur une machine
disposant de systemd utilisateur :

```bash
omnitest service install --enable --linger
omnitest service status
```

`--linger` demande le maintien du service utilisateur après déconnexion ; cela dépend des
permissions et de la configuration de la machine. Le service peut également être lancé par
un autre superviseur avec `omnitest serve`. Il reprend les campagnes déjà soumises et les
publications en attente ; il ne programme pas automatiquement de nouvelles campagnes.

Le backend actuel utilise les groupes de processus Linux et `/proc`. Il convient aux tests
des projets autorisés ; il n'est pas un sandbox contre un programme hostile qui se détache
volontairement de sa session. La reprise se fait par unité, pas au milieu des instructions.

## Vérification du logiciel

Les tests d'Omnitest demandent Python 3.10 ou plus avec le module `venv`, conformément à
la version de [pytest fixée dans les dépendances de test](https://pypi.org/project/pytest/9.2.0/).

```bash
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements-test.txt
nim c -d:release --path:src -o:bin/omnitest src/omnitest.nim
.venv/bin/python tests/run_all.py bin/omnitest
```

La suite utilise de vrais processus, compilations Nim, cas pytest et dépôts Git temporaires.
Elle couvre les profils, les sections `.yek` avec des clés fictives, leur isolation et leur
rotation, les projets mixtes, le cache, les dépendances, les timeouts, la mort
du contrôleur ou du worker, les descendants, la dérive du code, les pushes répétés et hors
ligne, ainsi que la conservation des fichiers locaux et de l'index Git.

Les tests de panne de processus ne constituent pas une expérimentation de coupure électrique
ou de redémarrage matériel. Les essais Git locaux sont complétés par la CI ; les identifiants
et politiques d'une installation personnelle doivent être vérifiés sur cette installation.
