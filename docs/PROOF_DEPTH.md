# Profondeur des preuves publiées

Chaque projet enregistré peut choisir **localement** le niveau de preuve de ses
prochaines campagnes. Le niveau par défaut (1) conserve le rapport habituel et
ne recherche aucun artefact. La fiche distante, le manifeste de test et les
variables d'environnement héritées ne peuvent pas augmenter ce niveau.

```sh
omnitest config atlas proof_depth 2
omnitest config atlas proof_depth 3  # maximum ; "max" est équivalent
omnitest config atlas proof_depth unset  # retour au comportement d'origine
omnitest config atlas
```

| Niveau | Contenu |
|---|---|
| 1 | Rapports et diagnostics habituels, sans collecte supplémentaire. |
| 2 | Niveau 1 + détails structurés publiables explicitement déposés par les tests. |
| 3 | Niveau 2 + tous les artefacts publiables explicitement déposés, par exemple traces, données de diagnostic ou pièces binaires. |

Le choix est enregistré dans le registre local, figé dans chaque nouvelle
campagne et préservé lors d'une reprise. Il ne modifie ni une campagne existante
ni ses rapports scellés. L'option `--no-publish` garde les preuves collectées
sur la machine de l'opérateur. Les mêmes règles de destination et de publication
que pour les rapports habituels s'appliquent.

## Contrat producteur, indépendant du langage et du projet

Les commandes de test et de préparation (y compris les exécutions approuvées
de recettes) reçoivent deux variables seulement lorsque le niveau dépasse 1 :

- `OMNITEST_PROOF_DIR` : répertoire local de dépôt, propre à la tentative,
  créé dans l'état Omnitest hors du checkout.
- `OMNITEST_PROOF_DEPTH` : chaîne `2` ou `3`.

Les adaptateurs de campagnes natives reçoivent le même contrat avec un
répertoire stable de campagne pour les opérations mutantes `prepare`, `start`,
`resume` et `stop`, avant la fin d'exécution. Ils ne reçoivent pas ces variables
pour les opérations de consultation ou de publication. Les preuves doivent donc
être déposées **avant** de déclarer l'exécution terminée.

Exemple de producteur Python, à adapter aux résultats réels :

```python
import json
import os
from pathlib import Path

directory = os.environ.get("OMNITEST_PROOF_DIR")
depth = int(os.environ.get("OMNITEST_PROOF_DEPTH", "1"))
if directory and depth >= 2:
    path = Path(directory) / "2" / "diagnostics.json"
    path.write_text(json.dumps({"checks_run": 42}), encoding="utf-8")
    if depth >= 3:
        # Construire une trace dédiée et expurgée, pas recopier un journal privé.
        (Path(directory) / "3" / "public-trace.jsonl").write_text(
            '{"event":"check_finished"}\n', encoding="utf-8")
```

Déposer les preuves dans les répertoires `2/` et `3/` uniquement. Les
sous-répertoires sont autorisés et les tentatives sont isolées ; le programme
doit écrire ses fichiers avant de quitter, y compris sur ses voies
d'échec. Ne pas écrire en dehors des répertoires de niveau. Un producteur qui
ne connaît pas ce contrat continue à fonctionner sans preuve supplémentaire.

## Frontière de publication et diagnostic

Le projet producteur reste responsable du caractère **publiable** de chaque
nom de fichier et de son contenu. Les clés, données privées, journaux de
transport bruts, archives privées, fichiers de configuration et reçus privés
ne doivent jamais être déposés. Omnitest ne parcourt ni le checkout, ni les
journaux, ni les répertoires de campagne arbitraires. Il refuse les liens
symboliques, les liens physiques, les fichiers spéciaux et les noms autres que
lettres ASCII, chiffres, point (non initial), tiret et souligné. Les noms sont
limités à 128 caractères. Pour les campagnes dont Omnitest connaît les secrets
d'environnement, leur présence littérale dans un nom ou un contenu entraîne
un refus. Cela **ne constitue pas** une analyse de données sensibles : notamment
Omnitest ne lit pas les clés privées gérées par une recette ou un adaptateur, ne
décompresse pas les archives et ne détecte pas les secrets encodés.

Limites actuelles : 1 000 fichiers, 4 000 entrées, 32 Mio par fichier, 128 Mio
au total et profondeur de chemin bornée. Un dépassement ou un fichier non sûr
refuse tout le lot de preuves additionnelles, pas le rapport normal. Un niveau
3 représente la totalité des preuves déposées conformément au contrat, pas une
copie du disque, ni la promesse qu'un producteur a enregistré toutes ses données.

Les campagnes terminées, réussies **ou échouées**, sont collectées et scellées
avant toute publication. La branche de résultats reçoit le manifeste
`runs/<run-id>/evidence/manifest.json` lié depuis `report.json`,
`report.md` et, s'il existe, `errorcard.json`. Les fichiers sont rangés sous
`evidence/<attempt-id>/<niveau>/...` (ou `evidence/native/<niveau>/...`).
Le manifeste indique niveau, taille cumulée, chemins, tailles, SHA-256 et état :

- `collected` : les fichiers explicitement déposés ont été capturés ; les
  compteurs par niveau révèlent les niveaux sans fichiers ;
- `not_provided` : aucun fichier du niveau demandé n'a été déposé ;
- `refused` : collecte supplémentaire rejetée, avec un code de cause contrôlé,
  aucun fichier additionnel transmis.

L'échec de collecte ne transforme ni un test réussi en échec, ni un test échoué
en réussite. Il est donc essentiel de vérifier l'état du manifeste lorsque
l'objectif est de produire un jeu de preuves complet. Le rapport normal reste
disponible et le manifeste est scellé ; une relance de publication vérifie
l'identité des blobs Git et ne réexécute pas les tests.

## Diagnostic de performance indépendant du projet

Le rapport de profondeur 1 (et la fiche d'erreur, lorsqu'elle existe) contient
`performance`, une synthèse numérique des tentatives de commandes, sans lire
les fichiers métier ni ajouter un test ou un appel réseau. Pour consulter les
mesures déjà persistées, y compris pendant une campagne :

    omnitest performance <projet-ou-run-id>

Une tentative ordinaire mesure sa durée totale, l'attente de capacité et le
temps d'exécution de la commande. Sous Linux, si `wait4` est disponible, la
récolte du processus fournit aussi le CPU utilisateur/système, son pic RSS
rapporté par le noyau (octets) et les compteurs d'entrées/sorties en blocs.
Les descendants non récoltés par la commande ne sont pas inclus ; le pic RSS
n'est ni une somme ni la mémoire totale simultanée. Le CPU peut dépasser le
temps mural (plusieurs threads). Les sommes de durées de tentatives qui se
chevauchent ne sont pas le temps mural de la campagne.

Les distributions indiquent le nombre d'échantillons, le total quand
additionnable, le p50 (médiane inférieure), le p90 et le maximum. Les mesures
historiques ou non disponibles restent nulles, jamais zéro inventé. La
consultation ne relance rien, n'envoie aucun signal et n'altère pas les
rapports déjà scellés. Un adaptateur natif ou une recette opaque doit publier
ses propres métriques internes via les profondeurs de preuve existantes ;
Omnitest ne déduit pas la latence fournisseur, les coûts ou les décisions
métier de simples mesures système.
