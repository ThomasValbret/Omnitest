# Kit commun des recettes approuvées (v1)

Opt-in `"recipe_kit": true` dans une recette existante. Pas de nouveau
contrôleur ni de protocole de campagne. Omnitest embarque le module Python
standard-library, le dépose dans le dossier privé de préparation sous
`omnitest-recipe-kit.py`, et vérifie que le plan contient son SHA-256
`recipe_kit_sha256`. Au lancement, le runner doit vérifier d'abord le SHA-256
canonique de plan.json et celui des octets du module avant de le charger.
Le fichier figé est réutilisable après une mise à jour d'Omnitest.

Le module fournit une lecture JSON bornée, l'empreinte d'approbation historique
(Python sort_keys, séparateurs compacts), la conversion décimale USD→micro-USD,
les inventaires de fichiers/arbres et leurs modes, une copie de dossier
sans liens, l'écriture atomique, la vérification d'un plan et de ses artefacts,
la sélection exacte de clés INI/.yek/Markdown, le contrôle des descripteurs de capacité,
le bail de ressource nommé, et le dépôt explicite de preuves publiques.
Les suites Python et les recettes d'autres projets peuvent l'adopter sans
dépendre de NimFactory. Python >= 3.11, POSIX.

Les clés restent lues par la recette **après** approbation. Le worker lui
transmet le nom de section local `OMNITEST_RECIPE_SECRET_SECTION` provenant de
l'enregistrement du projet, et non de la carte. Depuis `CREDENTIAL_FORMAT_VERSION = 2`,
la lecture suit le contrat éprouvé de NimAgentLibrary : fichier régulier borné,
sans lien symbolique, accessible selon les droits du système. Aucun contrôle
supplémentaire d'UID/mode ni changement des permissions. Rubriques exactes
`Projet`, `[Projet]`, `# Projet`, `Projet :`, `Projet=` ; libellés historiques
`ollama_key` et `OLLAMA_API_KEY`, avec séparateurs =, : ou espace. Les autres
projets ne fournissent jamais de repli, les doublons ciblés sont refusés.
Les plans précédemment figés conservent leur ancienne sémantique : préparer
un nouveau plan pour bénéficier de cette correction. Aucune substitution de
section ni d'identité fournisseur. Ne jamais déposer les
valeurs, le fichier de clés, les prompts, ni les sorties brutes.

Le projet garde ses commandes, ses schémas de mission, ses oracles et son
registre des dépenses. `capacity_fds(n)` vérifie les grants et retourne
les descripteurs à transmettre via pass_fds aux enfants propriétaires.
`resource_lease` est coopératif : l'appelant doit garder le bail jusqu'à la
fin de l'opération, transmettre le descripteur retourné via `pass_fds`
si un enfant possède l'opération, et ne jamais inférer un coût ou un verdict du bail.
`public_json` reçoit uniquement une projection explicitement expurgée et
respecte la profondeur choisie localement. Les erreurs et traces privées
restent hors publication.

Les recettes non opt-in et leurs plans historiques restent inchangés.
Le kit n'est pas un sandbox ; il suppose un runner et un espace de test
de confiance, et ne protège pas contre un processus hostile partageant l'UID.

Référence de compatibilité : [lecteur de credentials NimAgentLibrary](https://github.com/ThomasValbret/NimAgentLibrary/blob/3c35a28df3a1b148248ee6a2c1bb48f1ba24b94d/scripts/qa/campaign_credentials.py) et ses tests. Ce kit ne lit pas les variables de clés globales, ni les variables scoping NimAgent : le chemin et la section locale viennent d'Omnitest.
