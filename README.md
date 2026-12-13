# Omnitest

**Des campagnes de tests Nim et Python, lancées en une commande et reprises après interruption.**

Omnitest est un programme Nim pour Linux. Il découvre les projets, actualise leur checkout Git,
prépare leurs dépendances, lance les tests, conserve les résultats et les publie dans un dépôt
central. Aucun modèle de langage n'est nécessaire pour son fonctionnement.

Chaque projet conserve son checkout et sa branche habituelle. Les rapports de cette installation
vont dans [ThomasValbret/Omnitest, branche results](https://github.com/ThomasValbret/Omnitest/tree/results).
Le logiciel ne crée aucune branche de travail ni aucun worktree dans les projets testés.

## Installation dans `/home/work/Omnitest`

Prérequis : Linux avec `/proc`, Git, un compilateur C, Nim 2.x, `libsqlite3` et les bibliothèques
OpenSSL. Le développement est vérifié avec Nim 2.4.2. Python et pytest sont nécessaires seulement
aux projets et aux tests qui les utilisent. La CI est configurée pour construire et vérifier
séparément les binaires Linux x86_64 et ARM64.
Les campagnes natives v2 nécessitent également **tmux 3.2 ou ultérieur**. Les suites
classiques Nim, pytest et argv conservent leur backend détaché et n'en dépendent pas.

```bash
mkdir -p /home/work
git clone --single-branch https://github.com/ThomasValbret/Omnitest.git /home/work/Omnitest
cd /home/work/Omnitest
bash install.sh
export PATH="$HOME/.local/bin:$PATH"
```

Pour mettre à jour une installation existante :

```bash
git -C /home/work/Omnitest pull --ff-only
bash /home/work/Omnitest/install.sh
```

L'installateur compile le binaire dans `/home/work/Omnitest/bin/omnitest`, crée la commande
`~/.local/bin/omnitest`, configure **`/home/work` comme racine des projets**, puis recherche les
dépôts existants. Il conserve l'état, les profils et les réglages de publication déjà présents.
Les clés par projet sont lues automatiquement dans **`/home/work/.sec/.yek`**, si ce fichier existe.
Pour une première configuration, les résultats vont dans `ThomasValbret/Omnitest`, branche `results`.
Il remplace le binaire atomiquement, sans réécrire les fichiers de configuration du shell.

Les options `--prefix`, `--work-root`, `--bin-dir` et `--state` permettent de choisir d'autres
emplacements ; `bash install.sh --help` présente les options. Ajouter `~/.local/bin` au `PATH`
de son shell si nécessaire. `config.nims` active HTTPS à la compilation.
Le programme n'a aucune dépendance Nimble à télécharger. SQLite et OpenSSL restent des
bibliothèques système ; le binaire n'est pas entièrement statique.

## Configuration initiale

```bash
omnitest setup --root /home/work \
  --results-repo https://github.com/ThomasValbret/Omnitest.git \
  --results-branch results
omnitest discover
omnitest projects
```

L'installateur effectue cette configuration. Les commandes ci-dessus permettent de la changer
manuellement. Sur une configuration neuve, la racine par défaut est `/home/work` lorsqu'elle
existe, sinon `~/work`. Une racine explicitement configurée reste prioritaire.

`discover` et **`projects` relancent tous les deux la découverte**. Le suffixe `work` est une
convention de nommage, pas une condition d'enregistrement. Les dépôts sont reconnus directement
sous la racine ou à travers plusieurs dossiers intermédiaires, notamment :

| Disposition | Exemple |
|---|---|
| Dépôt direct | `/home/work/Omnitest` |
| Dossier de projet habituel | `/home/work/nimagentwork/NimAgentLibrary` |
| Dépôt dans le dossier du projet lui-même | `/home/work/monprojetwork` |
| Dossiers intermédiaires | `/home/work/atelier/sources/mon-repo` |

Une fiche `.omnitest.json` n'est **pas nécessaire pour être référencé**. Elle devient nécessaire
pour définir et lancer une campagne. La découverte n'exécute aucune commande de test, ne génère
aucune fiche et ne modifie pas les dépôts.

Le parcours s'arrête à la racine d'un checkout : les sous-modules et les dépôts imbriqués dans
ses dépendances ne deviennent pas d'autres projets. Les répertoires techniques, notamment
`.sec`, sont exclus. Un lien vers un checkout déjà situé sous une racine configurée est
dédupliqué ; les liens vers des arbres extérieurs ne sont pas explorés automatiquement.
Les dossiers ordinaires sans Git restent silencieux ; un prochain scan retrouve un dépôt
cloné entre-temps. Le service effectue aussi cette découverte périodiquement.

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
`init` produit une fiche de départ en reconnaissant Nimble, pytest et les projets uv. Relire et
committer cette fiche avant une campagne synchronisée avec GitHub. Les conventions détectées
ne remplacent pas la connaissance des commandes et prérequis propres au projet.

Les alias déjà enregistrés sont conservés, ainsi que leurs profils. Pour un nouveau projet,
le nom de la fiche est utilisé lorsqu'il est disponible ; sinon le nom du dossier de projet
sert de base, en retirant son éventuel suffixe `work`. Plusieurs dépôts dans un même dossier
reçoivent des alias distincts fondés sur leurs noms. Les collisions sont résolues par des
suffixes stables, sans abandonner silencieusement les dépôts suivants.

La sélection dans **toutes les commandes**, y compris `status`, `logs` et `resume`, ignore
la casse et reconnaît `nimagent` / `nimagentlibrary`. Un nom enregistré exact reste prioritaire.
Le chemin du checkout peut aussi servir de sélecteur. En cas d'ambiguïté entre plusieurs
entrées anciennes, Omnitest affiche les choix et demande un nom exact ou un chemin ; il ne
choisit pas un autre dépôt par ressemblance. Les profils et historiques conservent leurs noms.

Un déplacement sur le même système de fichiers peut être reconnu par l'identité physique
du checkout et de son répertoire Git : l'alias et le profil sont alors conservés. Une simple
égalité d'URL Git ou de commit ne fusionne jamais deux clones. Un ancien chemin disparu reste
visible comme manquant lorsque son identité ne permet pas de reconnaître le nouvel emplacement.

## Utilisation quotidienne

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

## Diagnostics et situations incomplètes

```bash
omnitest projects
omnitest env check nimagent
omnitest doctor nimagent
omnitest doctor
```

La liste des projets distingue les dépôts prêts, absents, vides, détachés ou défectueux.
Un fichier `.git` pointant vers un ancien worktree ou une erreur de confiance Git possède
un diagnostic et une piste de correction, plutôt qu'un simple code 128. Le problème d'un
dépôt n'interrompt pas l'enregistrement des autres. Deux vrais clones ou worktrees restent
des entrées distinctes ; leur présence ne provoque aucune suppression de dossier ou branche.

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

## Git, nettoyage et résultats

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
