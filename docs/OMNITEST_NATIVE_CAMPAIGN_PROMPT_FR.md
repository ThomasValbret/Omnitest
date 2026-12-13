# Prompt de développement — campagnes natives, tmux et reprise dans Omnitest

Date de la spécification : 13 décembre 2026.

Ce document est un mandat pour les codeurs. Il décrit un travail à réaliser ; les nouveaux champs et commandes proposés ci-dessous ne sont pas encore disponibles dans Omnitest 0.1.3. L'inspection préparatoire a été faite en lecture seule, sans campagne, appel modèle ni accès aux clés du VPS. La version 0.1.3, arrivée pendant la revue, et son correctif de masquage des diagnostics ont été relus avant la livraison pour intégrer les changements intervenus.

## 1. Mission et résultat attendu

Vous intervenez sur **ThomasValbret/Omnitest**. Livrez le parcours suivant, utilisable sur le VPS existant :

```bash
omnitest nimagent
```

Cette commande doit retrouver la fiche versionnée du projet, sélectionner le lot de campagne prévu, vérifier ses prérequis, utiliser le budget déjà autorisé, lancer réellement le runner dans une session **tmux**, retrouver cette même campagne après déconnexion ou crash, puis publier ses résultats sur GitHub. L'opérateur ne doit plus assembler des commandes `git`, des chemins d'évidence, des options financières et des commandes tmux à chaque reprise.

L'intégration doit devenir réutilisable par d'autres dépôts. Conservez les mécanismes existants pour les commandes, les suites Nim et les suites pytest ; ajoutez un contrat commun pour les projets qui possèdent leur propre lanceur de campagne. Ne réimplémentez pas le banc NimAgent dans Omnitest.

Le livrable principal est **une intégration Omnitest fonctionnelle et sa fiche NimAgent**, pas uniquement un tutoriel indiquant comment lancer `campaign.py` à la main. Les éventuelles extensions nécessaires au runner NimAgent doivent être petites, explicites et livrées séparément dans son dépôt.

## 2. Références inspectées et état de départ

Commencez par relire les branches actuelles et leurs instructions locales. Les références suivantes sont les instantanés audités, pas une permission d'écraser des changements ultérieurs.

| Projet | Révision inspectée | Situation constatée |
| --- | --- | --- |
| Omnitest | `2c8a79fc1e252a85f862c3961b8a203de363528e` | Version 0.1.3, fiches strictes v1, commandes et suites Nim/pytest, détachement Linux, reprise durable et publication centrale. Alias NimAgent, diagnostics résilients et masquage des diagnostics ajoutés. Pas de backend tmux ni de protocole de campagne native. |
| NimAgentLibrary | `cbfbdfa65bedf2eb02f60332574e2a82d372f1ad` | Tête de la PR #203 au moment de l'inspection : campagne `context` et allocation OpenAI supplémentaire. La PR #202 est intégrée ; #203 reste à vérifier avant de choisir la source du premier lancement. |
| NimFactory | `0bc23a064d48c7178d5375a94b826a47953ed503` | Tests Nim/commandes et runner `scripts/m12_campaign.py`, budget natif. Aucune fiche Omnitest trouvée dans l'arbre inspecté. Pas de reprise générale exposée par ce runner. |
| Talevyr | `8718b7ed144605a411537b438f7798b6b3d1626c` | pytest, unittest, recettes Python/shell et Playwright. Aucune fiche Omnitest trouvée dans l'arbre inspecté. |

Omnitest publie déjà des rapports réels sur sa branche `results`. Le rapport de son propre run `run-20261213T054551-a92e58e952f1871c` porte la révision `ebd1a4c…` et quatre unités réussies. Cela confirme ce parcours de publication, sans démontrer l'intégration native NimAgent demandée ici.

### Ce qu'il faut conserver

- `projects.nim` récupère une fiche à un SHA Git déterminé, fait un fetch de ce SHA, puis un fast-forward du checkout existant et vérifie le blob de la fiche.
- `runtime.nim`, `common.nim` et `storage.nim` possèdent déjà des verrous, une barrière avant exécution, des reçus atomiques, SQLite WAL avec synchronisation durable et l'identité des processus par PID, boot ID et heure de création.
- Le contrôleur détaché et les workers survivent déjà à une simple coupure du terminal. `serve` et le service utilisateur savent reprendre certains travaux soumis.
- `publisher.nim` produit des rapports sur liste de champs autorisés, les scelle et réessaie les publications indépendamment des tests. Il réconcilie déjà une publication dont l'accusé de réception a été perdu.
- Les profils et la configuration locale identifient le projet, les secrets et la destination Git. Une fiche distante ne doit pas choisir une autre identité locale.
- `selection.nim` résout désormais les alias NimAgent et les chemins sans renommer les historiques. `diagnostics.nim` traite les projets incomplets et la consultation des clés sans fiche. La v0.1.3 conserve les configurations partielles et bloque le replay lorsqu'un résultat durable existe mais est corrompu ; préserver ces protections.
- Distinguer une contention de verrou (`LockBusyError`) d'une erreur de permissions ou d'OS, et un reçu absent d'un reçu illisible/incohérent. Conserver les diagnostics de checkout `runnable`/`syncable`, la lecture non bloquante des fiches et le suivi de logs attaché au run sélectionné au départ.

### Écarts à corriger

1. Une campagne payante est actuellement une commande opaque si on la met dans `tests[].argv`. Omnitest ne connaît alors ni son plan, ni son ledger, ni ses reçus métier.
2. `replayable` vaut actuellement `true` par défaut pour les unités. Une répétition générique de commande n'est pas une reprise de campagne payante.
3. Mettre `tmux new-session -d …` dans une unité ordinaire produirait un faux succès à la création de la session. Le worker actuel interprète le code retour du processus qu'il a lancé, puis nettoie ses descendants.
4. Le worker n'a pas d'entrée interactive. Le plan natif doit donc être autorisé avant sa phase payante, à partir de l'autorisation opérateur existante.
5. Le format `.yek` accepté par Omnitest est plus restreint que celui utilisé par NimAgent et décrit par l'opérateur.
6. Le booléen natif `qualified` et les codes de sortie ne décrivent pas à eux seuls la réussite des modèles. Les rapports doivent conserver plusieurs dimensions.

## 3. Architecture demandée : un protocole, plusieurs adaptateurs

Conservez quatre mécanismes distincts sous la même CLI et le même registre de projets :

| Mécanisme | Usage | Granularité et reprise |
| --- | --- | --- |
| Commande `argv` | Build, unittest, script de QA, recette navigateur | Une commande reste une unité opaque ; reprise seulement si explicitement sûre. |
| Suite `nim` | Fichiers de tests Nim | Granularité actuelle par fichier, avec compilation et résultat traçables. |
| Suite `pytest` | Tests Python collectables | Granularité actuelle par cas ou fichier, identifiants structurés. |
| Campagne native | NimAgent et autres runners avec leur propre plan/état | Reprise déléguée au runner ; Omnitest conserve les références et supervise. |

Introduisez un protocole versionné, par exemple `omnitest-native-campaign/1`. Le choix des noms de fichiers est libre ; les garanties ci-dessous sont obligatoires. Le cœur d'Omnitest reste en Nim. Le runner Python déjà présent dans NimAgent peut rester en Python ; aucun orchestrateur Python général supplémentaire n'est nécessaire.

Les adaptateurs déclarent leurs capacités : préparation, plan sans inférence, démarrage idempotent, observation, reprise native, arrêt, export, publication et autorité financière. Une capacité absente doit produire un résultat explicite, jamais une promesse déduite d'un nom de script.

### Opérations du protocole

| Opération | Contrat |
| --- | --- |
| `describe` | Retourne version du protocole, capacités et paramètres reconnus. Aucun effet métier. |
| `plan` | Fige ou retrouve un plan déterministe et son identité, sans inférence. Peut préparer les éléments locaux requis par le runner. |
| `prepare` | Exécute les prérequis et vérifie les preuves réutilisables ; retourne ce qui a été exécuté, réutilisé ou refusé. Zéro appel modèle. |
| `start` | Démarre exactement le plan autorisé et le répertoire natif réservé, après écriture durable de l'intention. Un appel répété ne crée pas une autre campagne. |
| `status` | Lecture seule de l'état, des compteurs et des références. Ne réconcilie pas en écrivant, ne migre pas une base et ne lance pas un processus métier. |
| `reconcile` | Sous verrou, confronte processus et reçus et détermine s'il faut observer, finaliser, reprendre ou bloquer. |
| `resume` | Reprend la même identité native si cette capacité existe. Ne recrée ni plan, ni budget. |
| `stop` | Demande un arrêt borné au processus possédé. Conserve les requêtes incertaines et les preuves ; ne clôture pas automatiquement la lignée financière. |
| `export` | Produit ou retrouve une projection publiable, avec liste de fichiers et empreintes. Zéro inférence. |
| `publish` | Publie/retrouve un export scellé et retourne un reçu Git vérifié. Zéro inférence. |

Les réponses doivent être des JSON versionnés, via fichiers atomiques ou un canal JSON séparé des logs. Définissez la représentation des erreurs, délais et capacités non prises en charge. N'analysez pas des lignes de terminal telles que `[49/384] …` pour décider de la reprise ou du coût.

Chaque réponse porte la version du protocole, un identifiant de requête et les identités disponibles à cette étape. `describe` porte au minimum le protocole et l'adaptateur ; les identités non encore créées sont absentes ou nulles selon le schéma. Après préparation du plan, `start`, `resume`, `stop` et `export` imposent `run_id`, `native_campaign_id`, `source_sha` et `plan_sha256`. Les opérations mutantes portent aussi une clé d'idempotence stable. Les formats inconnus ou les identités discordantes bloquent l'action concernée avec un diagnostic précis.

## 4. Fiche versionnée et configuration locale

Faites évoluer explicitement le schéma vers une v2 tout en conservant la lecture des fiches v1. Le parseur v1 actuel rejette les champs inconnus : documenter une nouvelle clé sans modifier le parseur n'est pas une livraison.

La v0.1.3 valide également les projets et runs dans `storage.nim`, à la lecture comme à l'écriture. Faire évoluer ces validateurs avec le protocole : ils imposent actuellement des sections v1, des unités `prepare|test` à argv, des statuts limités et `project_record.path == run.path`. Définir les champs d'exécution native et leurs états sans déguiser un runner en unité argv ni remplacer arbitrairement `run.path`. Conserver la lecture des anciens runs et diagnostiquer les versions incompatibles sans réinitialiser la base.

Gardez `.omnitest.json` comme point d'entrée commun. Une fiche peut nommer plusieurs campagnes et un lot par défaut. Si elle référence un fichier de campagne séparé, celui-ci doit appartenir au même commit et son empreinte doit être gelée ; aucun téléchargement mutable supplémentaire pendant la reprise.

Exemple **proposé pour la v2**, à rendre valide par le schéma livré :

```json
{
  "schema_version": 2,
  "name": "nimagent",
  "default_campaign": "context-comparison",
  "campaigns": [
    {
      "id": "context-comparison",
      "request_id": "nimagent-context-2026-12-13",
      "driver": "native_campaign",
      "adapter": "nimagent",
      "protocol": "omnitest-native-campaign/1",
      "backend": "tmux",
      "parameters": {
        "campaign_version": "context",
        "request_seconds": 120,
        "repetitions": 2
      },
      "bindings": {
        "financial_parent": "nimagent-context-parent",
        "offline_evidence": "nimagent-qualified-offline",
        "credentials": "nimagent-project-keys",
        "authorization": "nimagent-context-authorized",
        "budget_allowance": "openai-eur5-2026-12-13"
      },
      "recovery": "native",
      "publication": "native_with_central_index"
    }
  ]
}
```

La fiche décrit l'intention. Les `bindings` sont des **références** résolues dans l'état local Omnitest, pas des valeurs de secrets ni des autorisations financières créées par le dépôt distant.

Pour l'installation connue, préparer la résolution locale de ces références :

- projet : checkout NimAgent enregistré sous `/home/work` ; ne pas supposer que le nom de son répertoire est l'identité de son compte fournisseur ;
- fichier partagé : `/home/work/.sec/.yek`, section NimAgent/NimAgentLibrary uniquement ;
- preuves financières et offline historiques : `/root/.local/state/nimagent/campaigns/live-e14d995a336d-637c77f4a098` ;
- allocation déjà approuvée : `openai-eur5-2026-12-13` ;
- preuves natives nouvelles : répertoire privé durable hors checkout, associé une fois au run Omnitest ;
- résultats centraux : dépôt `ThomasValbret/Omnitest`, branche `results` ;
- résultats natifs NimAgent : dépôt `ThomasValbret/NimAgentLibrary`, branche `qa/live-campaigns`.

Ces chemins sont des valeurs de migration propres au VPS, pas des constantes universelles. Si une campagne contextuelle a déjà été créée depuis ce parent, **retrouvez et adoptez son successeur vérifié**. N'essayez pas de réclamer le même parent pour un second enfant. Une recherche de preuves doit vérifier l'identité et la lignée ; le dernier répertoire par date ne suffit pas.

La commande `omnitest nimagent` doit fonctionner après cette installation initiale, sans repasser les références locales à chaque appel. En cas de référence manquante ou de plusieurs candidats incompatibles, afficher l'élément à résoudre et les candidats non secrets, pas relancer une campagne par défaut.

Conserver l'alias CLI stable `nimagent` vers le projet NimAgentLibrary déjà enregistré, avec ses profils et ses anciens runs. Cette sélection est maintenant implémentée dans `selection.nim` en v0.1.3 : nom exact, comparaison insensible à la casse, alias documenté puis chemin ; les ambiguïtés sont signalées. Le champ `name` d'une nouvelle fiche ne renomme pas un projet déjà découvert. Ne réimplémentez pas cette sélection dans l'adaptateur et ne créez pas deux enregistrements pour le même checkout.

## 5. Sélection, source et identité d'une campagne

Enregistrer durablement au minimum :

- projet et run Omnitest ; `request_id` de la fiche ;
- origine, commit et empreinte de la fiche ; commit du SDK et du runner ;
- adaptateur, version de protocole et identité de son exécutable ;
- paramètres effectifs, identité native, répertoire natif et SHA-256 du plan ;
- référence du reçu d'autorisation et du parent financier ; allocation appliquée ;
- session tmux, socket, identités des processus et génération de démarrage ;
- état d'exécution, résultats métier, budget et reçus de publication.

Pour adopter une campagne native existante, distinguez le checkout enregistré pour la découverte des fiches de son **checkout opérateur historique**. NimAgent enregistre notamment `owner.json.repository`, `operator_sha` et les paramètres ; son contrôle compare le chemin du dépôt autant que le SHA. Conserver et utiliser ce chemin, le cwd, le script et l'interpréteur historiques, ainsi que l'output et les paramètres exacts. Un autre checkout au même SHA ne suffit pas. Préserver aussi le worktree opérateur d'origine, pas seulement `<output>/sdk` ; ne déplacez pas la campagne et ne modifiez pas `owner.json` ou les reçus pour lui faire accepter un autre chemin. Si cet environnement historique a disparu ou changé, diagnostiquer le prérequis sans créer une autre campagne. Une divergence dans le checkout de découverte ne doit pas à elle seule invalider une exécution historique correctement isolée et vérifiée.

Une reprise utilise ces valeurs gelées. Elle ne fait pas un `git pull` préalable susceptible de changer le runner, ne régénère pas le plan depuis `main`, et ne remplace pas un modèle indisponible par un autre.

Pour une nouvelle campagne, réutilisez `syncProject` et ses contrôles. Préservez le checkout habituel, les modifications locales et les autres projets. Aucune résolution automatique par `reset --hard`, `clean -fd`, stash, changement de branche ou worktree Omnitest supplémentaire. Les espaces de travail privés créés par le runner NimAgent restent sous sa responsabilité et doivent être identifiés comme tels.

Tant que le correctif d'allocation #203 n'est pas dans la branche enregistrée, le lancement doit vérifier un checkout configuré sur la révision requise ou bloquer précisément sur ce prérequis. Ne faites pas croire qu'un `main` ancien possède l'allocation. L'épinglage d'un commit ne doit pas devenir un changement de branche caché.

### Sémantique du raccourci

1. Si la demande possède une campagne active, observer/rejoindre cette campagne.
2. Si elle possède une campagne interrompue et reprenable, réconcilier puis reprendre cette campagne.
3. Si son exécution est terminée mais la publication en attente, réessayer seulement la publication.
4. Si cette même demande est terminée et publiée, afficher son résultat et ses liens ; **ne pas recommencer une campagne payante**.
5. Si une nouvelle demande compatible existe et possède son autorisation, créer sa campagne une fois.

`--new` ou une demande successorale sont des actions explicites. Elles ne donnent pas droit à une nouvelle allocation, ne ferment pas silencieusement une campagne active et n'annulent pas ses réservations. Conserver le comportement actuel des fiches v1 lorsque cela n'implique pas ces campagnes payantes.

## 6. Intégration exacte de NimAgent

Le lot à sélectionner est **`context`**, et non la précédente matrice de 384 essais. Sa conception gelée prévoit : quatre profils OpenAI/Ollama, corpus nominaux de 16 384 et 65 536 tokens estimés, politiques `full`/`composer`, architecture `react`, deux répétitions, **32 trajectoires de trois questions**, au maximum **384 POST physiques**. Les trois questions sont `initial`, `reuse`, `update`.

Omnitest ne modifie ni les cas, ni les oracles, ni la sélection de contexte, ni les profils fournisseur. Il affiche la progression dans les bonnes unités et conserve les compteurs physiques natifs. Les corpus nominaux sont des estimations ; les tokens facturables réellement rapportés sont une autre mesure.

Traduction actuelle vers le runner :

```text
python3 scripts/qa/campaign.py
  --campaign-version context
  --output <répertoire natif durable réservé>
  --carry-budget-from <parent financier vérifié>
  --reuse-offline-from <preuves offline vérifiées>
  --budget-allowance openai-eur5-2026-12-13
  --request-seconds 120
  --allow-shared-key-file
```

Ces arguments sont communs au premier `--plan`, au `--prepare` puis au `--live`. Le pont conserve les arguments exacts qui ont créé le plan. L'allocation n'est présente que pour la transition à laquelle elle appartient ; un descendant ne la réapplique pas.

Séquence requise :

1. Résoudre source, fiche, références locales et éventuel successeur existant.
2. Réserver durablement l'identité et le répertoire, puis appeler `--plan` sans modèle.
3. Lire `plan.json`, vérifier son SHA et sa conformité à l'autorisation locale : projet, source admise, expérience, profils, plafonds, POST maximum et publication.
4. Appeler `--prepare` et conserver les preuves exécutées/réutilisées.
5. Démarrer sous tmux `--live --authorize-plan <SHA exact du plan>` avec les mêmes paramètres et le même répertoire.
6. Observer les reçus natifs, puis importer les résultats et les reçus de publication.

**Cas terminé à observer avant tout appel :** dans la version native inspectée, `campaign_live.main` traite un `summary.complete` existant avant les branches `--plan`/`--prepare`, et peut alors finaliser la publication, voire charger les clés pour son scan. Un appel aveugle à `--plan` sur un output terminé n'est donc pas une simple lecture. Le pont lit d'abord l'état et le plan existants sans mutation ; il réserve la finalisation à l'opération de publication autorisée. Une extension native peut rendre ces modes strictement séparés. Ajouter un test contre cette branche précise, notamment avec `--no-publish`.

Il n'existe actuellement ni CLI native `--status`, ni `--export-only`, ni `--no-publish`. Ne les inventez pas dans une fiche supposée fonctionner : ajoutez une petite interface native documentée si le protocole en a besoin, ou implémentez un lecteur/bridge versionné contre les formats vérifiés.

`status` doit rester en lecture seule : `inspect_live_receipt()` peut modifier un reçu périmé, et construire un `Ledger` peut effectuer des migrations SQLite. N'utilisez pas ces chemins mutateurs pour afficher un statut. Ouvrez la base en lecture seule et lisez un instantané cohérent, ou exposez une opération native dédiée.

## 7. Budget et autorisation opérateur

**NimAgent reste l'unique autorité sur l'admission de chaque POST.** Omnitest peut afficher et agréger les montants, mais ne tient pas un second compteur qui réautoriserait des dépenses. Un adaptateur payant doit déclarer l'autorité financière effective ; un simple champ `budget` affiché dans une fiche ne constitue pas un contrôle.

L'opérateur a explicitement confirmé **5 € disponibles pour la suite OpenAI**, avec conservation de l'historique. Dans le correctif natif inspecté, l'allocation nommée vaut `5_410_000` micro-USD selon la conversion déjà gelée. Le plafond cumulé est la comptabilisation héritée vérifiée plus cette disponibilité supplémentaire. L'exemple historique donne `3.770809 + 5.41 = 9.180809 USD` ; ces nombres ne doivent pas être recopiés comme soldes actuels sans relire le ledger. Ollama conserve son enveloppe et son historique, sans crédit supplémentaire implicite.

Exigences financières :

- conserver les usages connus et les réservations incertaines ; ne pas présenter une réservation comme une facture constatée ;
- appliquer l'allocation nommée une seule fois dans la lignée ;
- reprendre le successeur connu si le parent est déjà revendiqué ; ne jamais supprimer `budget-successor.json` pour débloquer une nouvelle dépense ;
- refuser un parent changé depuis le plan ; aucun POST avant réconciliation ;
- ne pas remettre les compteurs à zéro après crash, mise à jour Omnitest, nouvelle session tmux ou rotation de clé ;
- un `--new` ne recharge pas le budget ; un nouveau lot hérite du plafond et de l'historique admissibles ;
- réservez avant l'envoi selon le mécanisme natif, y compris les retries et appels auxiliaires ;
- un POST envoyé sans reçu final reste incertain, avec sa réservation ; aucune répétition automatique destinée à « compléter » le résultat ;
- si le budget ne permet plus la prochaine réservation, publier le blocage et l'état partiel au lieu de créer une autre campagne.

L'autorisation locale doit lier l'intention, les limites et la projection publique acceptées. Pour le lancement courant, réutilisez l'autorisation de l'opérateur : ne lui redemandez pas ses 5 € à chaque démarrage. La fiche distante ne peut pas augmenter ce plafond, changer de compte ou élargir le panel sans une nouvelle décision explicite.

Ne répondez pas automatiquement `yes` à une question dans tmux. Vérifiez le plan puis transmettez son SHA exact à `--authorize-plan`. Une autorisation sauvée incompatible doit conduire à un diagnostic, pas à l'effacement de son fichier.

## 8. Backend tmux et propriété des processus

Livrez un backend de supervision tmux réel, distinct des unités de tests. Gardez le backend de processus détachés existant pour les projets qui l'utilisent.

Exigences :

- une session nommée de façon déterministe à partir du run, sur un socket Omnitest identifié ;
- pour les nouveaux démarrages, la campagne/son contrôleur s'exécute réellement dans cette session ; le pane ne doit pas être uniquement un `tail -f` décoratif ;
- l'acquisition des verrous et l'écriture durable du permis de lancement précèdent toute exécution payante ; la propriété exclusive doit rester détenue ou transférée de façon vérifiée au worker/runner sous tmux pendant toute son activité, y compris si le lanceur meurt. Détenir le verrou seulement pendant `new-session` ne suffit pas ;
- le code retour zéro de `tmux new-session` signifie « session créée », jamais « tests réussis » ;
- persister les IDs de session/window/pane et l'identité du processus possédé ; un nom tmux seul ne prouve pas cette propriété ;
- les workers restent correctement suivis même si le serveur tmux existait avant le run ou vit hors du groupe de processus du lanceur ;
- deux invocations concurrentes retrouvent la même campagne et ne créent pas deux sessions actives pour elle ;
- commandes internes à arguments séparés et identifiants contrôlés ; pas de concaténation shell de valeurs de fiche ou de secrets ;
- aucune clé dans argv, nom de session, titre de fenêtre, variables globales du serveur tmux ou rapports ;
- arrêt ciblé sur la campagne possédée ; aucun `kill-server` général ni signal à un PID réutilisé ;
- fin lue dans un reçu durable, même si le pane a disparu ; affichage final et liens conservés dans le rapport.

Ajouter `omnitest attach nimagent` et afficher la session depuis `status`. Le détachement de l'affichage ne demande pas l'arrêt. Protéger la session de la configuration interactive d'un tmux personnel susceptible de modifier ce comportement, sans toucher à cette configuration.

Exception de migration : une campagne déjà active lancée manuellement hors tmux s'adopte et s'observe dans son environnement actuel. On ne la déplace pas de force dans un pseudo-terminal et on ne démarre pas un second runner pour satisfaire le backend. Le statut indique cette origine ; tmux devient obligatoire au prochain démarrage ou à la prochaine reprise native sûre. `attach` indique honnêtement l'absence de session pour le processus historique.

La version native inspectée n'a pas d'opération CLI `stop` ni de coordination par `SIGTERM` et ses workers utilisent leurs propres sessions de processus. L'adaptateur doit ajouter une coordination d'arrêt avec le runner, ou vérifier puis arrêter séparément les groupes qu'il possède avant de réconcilier les reçus. Tuer seulement le pane tmux ou le processus Python principal ne prouve pas l'arrêt des workers, de la passerelle ou des requêtes en cours.

Le `doctor` vérifie tmux avant les opérations coûteuses. Si le backend demandé est absent, produire une erreur courte avec l'action d'installation ; aucun repli silencieux qui affirmerait que tmux a été utilisé.

## 9. Matrice de récupération

La persistance et les reçus sont la source de vérité ; tmux fournit le terminal durable tant que l'hôte tourne. Le supervisor/relancement reconstruit l'exécution après un redémarrage de l'hôte.

| Situation | Comportement requis |
| --- | --- |
| Déconnexion SSH | La campagne continue ; la même commande retrouve le run et sa session. |
| Mort du contrôleur Omnitest, worker ou runner encore vivant | Observer/adopter la propriété prouvée et attendre ; aucun second lancement. |
| Mort du runner ou du serveur tmux | Examiner reçus, processus survivants et ledger, puis appeler la reprise native si elle est permise. |
| Crash après envoi fournisseur, avant reçu | Conserver l'incertitude et le hold. La reprise native poursuit seulement le travail qu'elle peut légitimement poursuivre. |
| Crash après reçu terminal, avant mise à jour Omnitest | Importer le reçu ; aucun essai supplémentaire. |
| Redémarrage VPS / PID recyclé | Anciennes identités invalides via boot ID/starttime ; réconcilier et recréer la session pour le même run. |
| Session homonyme étrangère | Ne pas s'y rattacher comme propriétaire, ni la tuer ; signaler le conflit. |
| Panne GitHub après les essais | Reprendre seulement les publications. |
| Budget épuisé / parent financier en conflit | Afficher un état bloqué stable, sans boucle automatique de relancement. |
| Arrêt volontaire | État `paused` ou interruption volontaire distincte ; le service ne redémarre pas par surprise. |
| Runner opaque sans reprise | Résultat interrompu/indéterminé, aucun replay implicite payant. |

Étendre `serve` : il reprend les campagnes déjà soumises et récupérables après une perte involontaire, ainsi que les publications en attente. Il ne soumet pas une nouvelle campagne payante à chaque changement de branche, scan ou redémarrage. Conserver la distinction avec les arrêts volontaires.

En v0.1.3, `needsRecovery` inclut les runs `blocked` dont `execution_complete` est faux. Cette possibilité de reprise après réparation d'un prérequis ne doit pas transformer un blocage financier natif en permission de relancer automatiquement une campagne payante.

Documenter l'activation du service utilisateur/linger pour une reprise automatique après reboot. Sans ce service, le prochain `omnitest nimagent` doit suffire à reprendre. Ne prétendez pas avoir testé un vrai reboot ou une coupure d'alimentation si seule une simulation de boot ID a été exécutée.

## 10. Préqualification et durée des reprises

Une reprise ne doit pas imposer les 148 tests Nim complets par défaut. Déléguez la décision de réutilisation à NimAgent, qui vérifie les reçus, les logs, le compilateur, l'hôte, l'inventaire et les changements de source autorisés.

Pour la transition inspectée, `--reuse-offline-from` vérifie les 148 reçus historiques, réutilise 147 commandes natives et exécute les contrôles Python actuels et les contrôles du worker context. Le rapport doit séparer ces nombres ; ne pas afficher « 148 tests réexécutés » ni « aucune vérification ».

Une modification des sources SDK, de la configuration de compilation ou des tests peut invalider une preuve. Un nouveau backend Omnitest, une reconnexion SSH ou un changement des seules permissions de `.yek` ne justifie pas à lui seul un nouveau passage complet. Lorsque la preuve est incompatible, afficher le motif et les vérifications nécessaires ; ne pas effacer l'évidence précédente.

Conserver l'identité réelle des exécutables utilisés lors de la préparation. Une variation du chemin de Python ne doit ni conduire à fabriquer un reçu compatible, ni déclencher par défaut toute la qualification Nim : diagnostiquer la commande/étape réellement concernée et appliquer le contrôle natif approprié.

## 11. Secrets et compatibilité du `.yek`

Le fichier existe déjà et est segmenté par projets, avec lignes blanches possibles. L'opérateur souhaite préserver cette séparation pour suivre les budgets. Ne le réécrivez pas, ne changez pas ses droits et ne le sourcez pas dans un shell.

Différence constatée : Omnitest accepte aujourd'hui `[nimagent]`/`[NimAgentLibrary]`; NimAgent accepte aussi les en-têtes nus, avec deux-points et certains en-têtes commentés. Le runner NimAgent ne prend pas les variables génériques `OPENAI_API_KEY`/`OLLAMA_API_KEY` comme repli : il utilise les noms préfixés de son projet ou son lecteur de section.

**Solution prioritaire pour ce lot : credentials délégués au runner natif.**

- Omnitest résout localement la référence du fichier et le projet attendu ; il transmet `--key-file` et le mode partagé déjà autorisé.
- Le chemin `plan`/`prepare` ne doit pas charger les clés ni être bloqué par le préparseur INI d'Omnitest. Adapter aussi l'appel précoce actuel à `buildEnvironment`, ainsi que `diagnosticSecrets`, `inspectEnvironment`, `diagnoseProject` et le masquage de `runSummary` ajoutés en v0.1.3 : un `doctor` ne doit pas refuser un format valide pour le lecteur natif. Préserver la consultation actuelle des clés sans fiche pour les projets classiques.
- Le lecteur natif sélectionne uniquement NimAgent/NimAgentLibrary. Ne pas copier le fichier multi-projets dans un worker ou un dépôt.
- L'environnement de départ reste filtré ; ni le serveur tmux ni les autres projets ne reçoivent toutes les clés du parent.
- Les événements communs et exports publics utilisent une projection sans valeurs sensibles. Les logs privés ne deviennent pas publiables parce que la lecture des credentials est déléguée ; traiter explicitement leur masquage et l'affichage après rotation.
- Conserver `--allow-shared-key-file`, déjà demandé par l'opérateur. Les droits seuls ne participent pas à la qualification Nim.

Une autre solution acceptable est d'étendre le parseur partagé avec les syntaxes historiques, des tests d'isolement et le mapping préfixé déjà possible dans `environment.map`. Ne cumulez pas deux lectures contradictoires. Quelle que soit la solution, une rotation de clé peut demander un contrôle de compte/projet ; elle ne crée ni `--new` ni allocation.

## 12. Résultat canonique et codes de sortie

Le résultat commun doit conserver séparément :

1. **Exécution** : planifié, préparé, en cours, interrompu, terminé ou refusé.
2. **Validité du banc** : qualification offline/native, dérive source, `invalid_harness`, limites d'observation.
3. **Résultats des essais** : passés, échoués, bloqués, indéterminés, non démarrés.
4. **État financier** : usages reçus, coût calculé, holds incertains, plafond cumulé, disponible, allocation et lignée.
5. **Publication** : en attente, publiée, désactivée ou en conflit, pour chaque destination.

Dans NimAgent, `qualified=true` signifie une campagne complète avec source propre et des résultats déterminés `passed` **ou** `failed`. Ce n'est pas « tous les modèles passent ». Le code retour 0 du runner peut donc accompagner des échecs métier ; le code 1 peut être terminal avec résultats bloqués/indéterminés. Le code 130 indique une interruption/incomplétude, et 2 un refus/erreur à contextualiser.

Ne mappez pas mécaniquement `exit 0` vers « tous les tests réussis » et `exit 1` vers « réessayer ». Documentez le code de sortie Omnitest pour les campagnes natives et le critère choisi : déroulement qualifié, résultat métier ou politique de seuil définie dans le plan. Aucun seuil de qualité nouveau ne doit être inventé pour le pilote actuel. Sans `--wait`, le retour de soumission ne prétend pas décrire le résultat final.

Pour la comparaison contextuelle, conserver les paires, taille de corpus, politique, modèle, répétition, qualité et métriques de tokens. Une économie n'est comparable que selon les règles natives de qualité et de comptabilité. Un token de cache absent reste `null`, pas zéro. Une source identique ne suffit pas à affirmer un cache hit. Omnitest n'altère pas les conclusions du rapport natif.

## 13. Publication GitHub : native et index central

Pour le premier lot, retenir **publication native NimAgent + synthèse centrale Omnitest**.

- NimAgent reste le producteur et publieur de son bundle sur `qa/live-campaigns`, sous `campaigns/<native_campaign_id>/`.
- Omnitest enrichit son rapport central `runs/<run-id>/` avec les identités, états et métriques admis, ainsi que les URLs, SHA Git et empreintes des preuves natives.
- Un seul composant possède chaque destination. Ne faites pas écrire les deux publieurs sur le même chemin ou la même branche.

Le bundle natif existant comprend `plan.json`, `receipts.json`, `budget.json`, `report.json`, `manifest.json`, ainsi que `context-comparison.json` pour ce lot et `preflight.json` lorsqu'il existe. Utiliser uniquement cet export vérifié. Aucune copie récursive du dossier privé, des prompts/réponses, du `.yek`, des variables, des logs HTTP ou de la base financière brute.

Le runner publie actuellement automatiquement les campagnes complètes ; il n'a pas `--no-publish`. Pour respecter `omnitest … --no-publish`, ajouter une option native testée ou refuser explicitement ce mode avant démarrage lorsqu'il ne peut être respecté. Il est interdit d'annoncer une publication désactivée alors que le runner pousse lui-même. Ne détournez pas sa branche vers `results` : il attend une branche `qa/`.

Chaque destination possède une outbox et un reçu indépendant. En cas de panne, conserver le bundle scellé et réessayer son transport. `--publish-only` sait réutiliser un bundle déjà scanné sans clés ; si le scan initial n'avait pas été fait avant le crash, le runner peut demander son accès local aux clés pour ce scan, sans inférence.

La synthèse d'exécution doit être publiable même si la publication native est encore en attente. Pour éviter de modifier ensuite un rapport déjà scellé, stocker les accusés de publication et liens vérifiés dans une pièce séparée/versionnée, ou retarder explicitement la seule pièce qui les requiert. Ne réécrivez pas le contenu immuable d'un run pour y glisser un nouvel état.

Publier aussi un échec, un blocage et une campagne définitivement close incomplète. Les instantanés provisoires d'une campagne reprenable, s'ils sont publiés, ont leur propre révision et portent clairement ce caractère ; ils ne deviennent pas des rapports finaux. Un push réussi ne prouve ni qualification ni réussite des modèles.

Propriétés requises : publication idempotente par identité et empreinte ; vérification du commit et des blobs distants ; retry après perte d'ACK ; concurrence avec un autre auteur sur `results` ; aucun force-push, changement d'index source ou passage par `git add` global. Une notification par commentaire, mail ou message à un tiers est hors périmètre : publier les artefacts Git demandés suffit.

## 14. Interface opérateur

Conserver les commandes existantes et compléter le parcours :

```bash
omnitest nimagent
omnitest plan nimagent
omnitest status nimagent --json
omnitest logs nimagent --follow
omnitest attach nimagent
omnitest resume nimagent --wait
omnitest stop nimagent
omnitest report nimagent
omnitest publish --pending
omnitest doctor nimagent
```

Rendre explicite dans l'aide quelles commandes sont nouvelles et leur syntaxe finale, et adapter la validation des options par commande ajoutée en v0.1.3. `plan`, `status`, `report` et `publish` ne doivent pas déclencher des appels modèle. Les permissions déjà accordées doivent suffire aux reprises ordinaires ; ne redemandez pas une confirmation à chaque sous-étape.

Le statut humain affiche en peu de lignes : lot, source, identité native, session, phase, progression, résultats déterminés/indéterminés/bloqués, disponibilité par fournisseur et publication. Afficher « reprend la campagne X » ou « campagne déjà terminée » lorsque c'est le cas. En cas de refus, préciser le prérequis et l'action utile, sans 148 lignes de compilation inutiles.

`stop` et `resume` restent différents d'une clôture définitive. Si une clôture native `--close-incomplete` est nécessaire, en faire une action explicite qui conserve le ledger et explique ses conséquences ; ne pas la déclencher pour une simple coupure SSH.

## 15. Extension aux autres dépôts

Livrer au moins quatre exemples validés : commande opaque, suite Nim, suite pytest et campagne native NimAgent. Les exemples v1 doivent continuer à fonctionner.

Pour **NimFactory**, la fiche offline peut utiliser ses tâches existantes. Son `scripts/m12_campaign.py` a un mode plan et un budget natif, mais crée `--out` avec `exist_ok=False` et n'expose pas `--resume`. Son Ollama déclaré est local, alors que celui de NimAgent est cloud. L'adaptateur doit annoncer ces différences. Tant qu'une reprise métier sûre n'est pas livrée, marquer cette campagne comme non reprenable automatiquement ; ne pas la maquiller en `replayable:true`.

Pour **Talevyr**, utiliser pytest pour les suites collectables et des argv explicites pour unittest/Playwright et les recettes. Un fichier nommé `live` peut être un validateur hors ligne ou une preuve synthétique : identifier le vrai effet avant de lui attribuer une capacité d'inférence, de budget ou de reprise.

Ne migrez pas tous les projets pour terminer ce lot. Livrez le contrat, le chemin NimAgent complet et des fiches démontrant les autres mécanismes. Toute intégration payante supplémentaire exige son propre compte/projet, son autorité financière et une autorisation ; celle de NimAgent ne s'étend pas aux autres dépôts.

## 16. Fichiers à travailler

| Fichier/module existant Omnitest | Évolution attendue |
| --- | --- |
| `src/omnitest/manifest.nim` | Schéma v2, campagnes et validation des capacités ; compatibilité v1. |
| `src/omnitest.nim` | Sélection/reprise idempotente, `attach`, statuts, erreurs, service et absence de nouveau run implicite après un résultat payé. |
| `src/omnitest/selection.nim`, `diagnostics.nim` | Conserver alias, historiques et diagnostics v0.1.3 ; rendre ces contrôles cohérents avec les campagnes et credentials délégués. |
| `src/omnitest/runtime.nim` | Backend tmux, protocole externe, réconciliation sans replay générique, états d'arrêt distincts. |
| `src/omnitest/common.nim`, `storage.nim` | Primitives durables, validateurs persistants v2, migrations compatibles, états natifs et séparation checkout enregistré/exécution historique. |
| `src/omnitest/projects.nim` | Récupération et gel des fiches ; aucun changement de source lors d'une reprise. |
| `src/omnitest/environment.nim`, `yek.nim` | Credentials délégués ou parseur compatible, environnement filtré, logs et priorités cohérentes. |
| `src/omnitest/publisher.nim` | Projection native autorisée, états par destination, liens et reçus sans altérer un rapport scellé. |
| `install.sh`, `README.md`, `docs/IMPLEMENTATION_CONTRACT.md` | Prérequis tmux, mise à jour sans perte d'état, parcours opérateur et contrat effectivement livré. |
| `tests/`, `examples/` | Recette bout en bout et exemples des quatre mécanismes. |

Créer au besoin des modules `backends/tmux.nim`, `campaign_protocol.nim` et `adapters/nimagent.nim` ; ce sont des emplacements proposés, pas des fichiers existants. Éviter de disperser des conditions `if project == nimagent` dans le moteur générique.

Côté NimAgent, les points de raccordement sont `scripts/qa/campaign.py`, `campaign_live.py`, `campaign_plan.py`, `campaign_lineage.py`, `campaign_budget.py`, `campaign_qualification.py`, `campaign_credentials.py`, `campaign_publication.py`, `campaign_close.py`, avec `docs/qa/context_comparison.md`. Livrer la fiche et les extensions natives dans une PR distincte, sans modifier les règles du SDK ou du benchmark pour faire passer l'intégration.

## 17. Recette obligatoire, sans dépense fournisseur

Utilisez un vrai tmux, les processus Omnitest réels, des remotes Git locaux et des fournisseurs contrôlés sur loopback. Un faux runner peut tester le protocole générique ; compléter par un test du pont avec les vrais formats/contrôles natifs NimAgent. Distinguer preuves simulées, intégration réelle hors ligne et essais fournisseurs. Aucun test de développement ne consomme les 5 €.

| Scénario | Preuve attendue |
| --- | --- |
| Premier lancement depuis la fiche | Bon lot `context`, source et plan gelés, budget hérité, une session tmux, références natives enregistrées. |
| Deux lancements concurrents | Un seul run/démarrage natif et une seule application de l'allocation. |
| Serveur tmux déjà présent, lanceur tué après création du pane | Propriété exclusive conservée par l'exécution native ; aucune fenêtre de double lancement. |
| Adoption d'un successeur depuis un autre worktree | Le cwd, le script, l'interpréteur et `owner.json.repository` historiques sont respectés ; aucune nouvelle revendication financière ni modification des reçus. |
| Campagne déjà vivante hors tmux | Adoption sans second runner ; origine affichée, tmux utilisé au prochain démarrage sûr. |
| Coupure du client/SSH | Le processus continue ; nouvelle invocation retrouve identité et session. |
| Contrôleur tué avec worker vivant | Adoption/attente, pas de second worker ni POST supplémentaire. |
| Mort runner/tmux | Réconciliation et reprise native ; essais acquittés non rejoués. |
| Reboot simulé et PID réutilisé | Ancienne identité rejetée, aucun signal à un processus étranger ; même plan et ledger à la reprise. |
| Crash après réservation/envoi, avant reçu | Hold conservé et résultat incertain ; aucune requête répétée automatiquement. |
| Crash après reçu final, avant enregistrement Omnitest | Import du résultat, compteur d'appels inchangé. |
| Parent changé, déjà revendiqué, ou descendant réappliquant l'allocation | Refus ou adoption du successeur correct, jamais crédit doublé. |
| Budget épuisé | Blocage publié avec détail des réservations ; aucune nouvelle campagne de contournement. |
| Reprise d'une demande déjà terminée | Résultat retrouvé, sans nouvelle dépense ; publication seule si nécessaire. |
| Autorisation existante, stdin fermé | Lancement possible par SHA exact ; plan différent refusé avant POST. |
| Modification des seules permissions `.yek` | Aucun chmod automatique, aucune requalification Nim induite. |
| Formats `.yek` et sections multiples | En-têtes et lignes blanches réels acceptés ; aucune clé d'un autre projet dans processus, logs publiés ou export. |
| Rotation de clé sélectionnée | Aucun nouveau budget/run automatique ; qualification indépendante préservée selon les règles natives. |
| Source ou fiche distante changée | La reprise conserve sa version ; la nouvelle demande est distincte. |
| Résultat natif `qualified=true` avec essais `failed` | Rapport fidèle, sans affirmer que tous les modèles ont réussi. |
| Exit 1 terminal / `invalid_harness` | Aucun replay générique ; erreur de banc distinguée d'un échec modèle. |
| Panne push et perte d'ACK | Reprise de publication uniquement, blobs vérifiés, pas de doublon. |
| Publication native en attente | Rapport d'exécution central et états des destinations cohérents, rapport scellé non réécrit. |
| `--no-publish` | Aucune publication native ou centrale ; sinon refus avant lancement si capacité non livrée. |
| `plan` sur un output natif déjà complet | Lecture du plan sans invoquer la branche native de finalisation, sans clés ni push. |
| Arrêt volontaire et redémarrage service | Pas de reprise surprise ; `resume` explicite réutilise l'identité. |
| Runner sans capacité de reprise | Interruption visible et non rejouée automatiquement. |
| Fiches v1 Nim, pytest et commandes | Compatibilité, isolation d'environnement et reprise existantes conservées. |
| Projet existant enregistré comme NimAgentLibrary | `omnitest nimagent` résout le même projet, ses profils et son historique, sans doublon. |
| Mise à jour du binaire Omnitest | État, profils, lignée et publications en attente conservés ; incompatibilité de protocole diagnostiquée. |

Les tests doivent vérifier les compteurs d'appels, les réservations, les IDs et les reçus, pas uniquement un code retour ou la présence d'un fichier. Les tests de crash doivent viser les transitions réellement à risque et rester bornés. Ne réexécutez pas toute la campagne NimAgent pour chaque modification documentaire.

## 18. Livraison et définition de terminé

Livrer par changements revus et cohérents : protocole/schéma ; backend tmux et récupération ; adaptateur NimAgent et configuration locale ; résultats/publication ; documentation et recette d'installation. Les dépendances entre la PR Omnitest et l'éventuelle PR NimAgent sont explicites, avec leurs SHA.

La livraison comprend :

1. Code, migrations et fiches valides ; pas de JSON de démonstration présenté comme opérationnel.
2. Preuves de la recette ci-dessus, identités exactes, tests réellement exécutés et limites restantes.
3. Mise à jour installable conservant l'état actuel du VPS.
4. Une initialisation unique des références locales et de l'autorisation déjà donnée ; aucun secret dans le dépôt.
5. Un lancement opérateur réduit à `omnitest nimagent`, puis cette même commande après une coupure.
6. Un lien GitHub final vers la synthèse centrale et les preuves natives vérifiées, y compris si la campagne est bloquée ou révèle des échecs de modèles.

Ne qualifiez pas cette intégration de terminée si elle se contente de lancer un script détaché, de montrer une session tmux ou de publier « exit 0 ». Il faut démontrer la continuité de la campagne, de son budget, de ses résultats et de sa publication.

## Sources de l'inspection

- [Omnitest, README à la révision auditée](https://github.com/ThomasValbret/Omnitest/blob/2c8a79fc1e252a85f862c3961b8a203de363528e/README.md).
- [Contrat d'implémentation Omnitest](https://github.com/ThomasValbret/Omnitest/blob/2c8a79fc1e252a85f862c3961b8a203de363528e/docs/IMPLEMENTATION_CONTRACT.md).
- [Manifestes Omnitest](https://github.com/ThomasValbret/Omnitest/blob/2c8a79fc1e252a85f862c3961b8a203de363528e/src/omnitest/manifest.nim), [runtime](https://github.com/ThomasValbret/Omnitest/blob/2c8a79fc1e252a85f862c3961b8a203de363528e/src/omnitest/runtime.nim), [CLI](https://github.com/ThomasValbret/Omnitest/blob/2c8a79fc1e252a85f862c3961b8a203de363528e/src/omnitest.nim), [publication](https://github.com/ThomasValbret/Omnitest/blob/2c8a79fc1e252a85f862c3961b8a203de363528e/src/omnitest/publisher.nim), [lecteur .yek](https://github.com/ThomasValbret/Omnitest/blob/2c8a79fc1e252a85f862c3961b8a203de363528e/src/omnitest/yek.nim).
- [Rapport Omnitest publié inspecté](https://github.com/ThomasValbret/Omnitest/blob/22e5d321f6faf87c2bed561760305b64c5a41687/runs/run-20261213T054551-a92e58e952f1871c/report.json).
- [NimAgent PR #203](https://github.com/ThomasValbret/NimAgentLibrary/pull/203), [contrat context](https://github.com/ThomasValbret/NimAgentLibrary/blob/cbfbdfa65bedf2eb02f60332574e2a82d372f1ad/docs/qa/context_comparison.md), [CLI native](https://github.com/ThomasValbret/NimAgentLibrary/blob/cbfbdfa65bedf2eb02f60332574e2a82d372f1ad/scripts/qa/campaign.py), [résultats et reprise](https://github.com/ThomasValbret/NimAgentLibrary/blob/cbfbdfa65bedf2eb02f60332574e2a82d372f1ad/scripts/qa/campaign_live.py).
- [NimFactory, campagne M12 inspectée](https://github.com/ThomasValbret/nimfactory/blob/0bc23a064d48c7178d5375a94b826a47953ed503/scripts/m12_campaign.py).
- [Talevyr, CI inspectée](https://github.com/ThomasValbret/Talevyr/blob/8718b7ed144605a411537b438f7798b6b3d1626c/.github/workflows/talevyr-foundations.yml), [recette multi-scénarios](https://github.com/ThomasValbret/Talevyr/blob/8718b7ed144605a411537b438f7798b6b3d1626c/qa/run_v296_inter_scene_campaign.sh).
- [tmux, guide officiel](https://github.com/tmux/tmux/wiki/Getting-Started) et [manuel](https://man.openbsd.org/tmux).
