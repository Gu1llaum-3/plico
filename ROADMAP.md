# Roadmap plico

> Philosophie constante : **orchestrer** `git`, `sops`, `docker compose` — ne rien
> réimplémenter. Chaque ajout doit rester compréhensible par un mainteneur seul.
> Pull-only assumé : pas de webhook, la fenêtre de déploiement est un choix, pas
> une contrainte.

## ✅ v0 — MVP (livré)

- Polling git par stack (clone/fetch incrémental, auth HTTPS par domaine via
  `GIT_ASKPASS` = le binaire lui-même, auto-réparation d'un clone corrompu)
- **Gate de backup pré-déploiement bloquant** (`.deploy/pre-deploy.sh` du repo
  prioritaire, fallback global ; `exit ≠ 0` → pas de déploiement, retry au tick
  suivant) + hook post-déploiement non bloquant
- Secrets SOPS **déchiffrés en mémoire** (`sops exec-env`, chiffrement partiel
  `.sops.yaml`/`encrypted_regex` supporté) ; mode tmpfs Linux en option
- `pull` + `up -d --remove-orphans` ; un pull qui échoue ne touche pas la stack
- Vérification post-up (healthchecks), verrou par stack, sémaphore global,
  arrêt gracieux qui draine les runs en vol
- `/healthz` sémantique, logs slog JSON avec `run_id`, state.json atomique,
  notifications ntfy dédupliquées (même échec = une seule alerte)
- Tooling : mise (tasks), lefthook, smoke test e2e (git + docker + sops/age)
  en CI GitHub Actions, releases GoReleaser (linux/darwin/freebsd × amd64/arm64)

## 🎯 v1 — Opérabilité (priorité 1 : le différenciateur)

C'est ce qui transforme le daemon en outil qu'on opère. Rien de tout ceci
n'existe dans doco-cd.

- [x] **Planning par stack** (F5, F7, F8) : expression cron + fenêtre horaire
      **stricte** (jamais de déploiement hors fenêtre ; fenêtre manquée =
      WARN, jamais rattrapée en retard), ancre persistée dans state.json
      (redémarrage dans une fenêtre ouverte → ré-ouverture ; fenêtre déjà
      honorée → pas de rejeu), `window >= poll_interval` imposé, surcharge du
      global par stack, opt-out `@poll`, timezone configurable, DST documenté
      (heure sautée = pas de run ; heure répétée = un seul run), `next_run`
      exposé dans /healthz
- [x] **Distinction check / apply** (F6) : `check = true` par stack (héritage
      du global) — hors fenêtre, fetch + diff à chaque tick et notification
      `deploy_queued` une seule fois par révision en attente (dédup persistée
      `last_queued_sha`, non ré-annoncée par l'apply de la fenêtre, nettoyée
      au succès) ; outcome `queued` visible dans /healthz
- [x] **CLI cliente** via socket unix (F24–F30) : `status`, `check-now`,
      `deploy-now` (`--force` pour redéployer la révision courante — la
      sortie de panne post-verify), `dry-run` (delta + commits en attente),
      `validate` ; `--skip-pre` interdit sans `--force` (imposé côté daemon)
      + notification `pre_hook_skipped` ; socket `/run/plico/plico.sock`
      recommandé (`<base_dir>/plico.sock` compatible), actions sérialisées
      par les verrous du deployer
- [x] **Installateur de release** : détection OS/architecture, latest ou
      version épinglée, binaire local, checksums, installation atomique,
      configuration systemd idempotente et rollback d'upgrade
- [ ] ~~config.d + deep-merge + SIGHUP (F21–F23)~~ **abandonné tel que
      spécifié** (juillet 2026 — raisonnement dans « Hors périmètre »).
      Ce qui remplace le besoin :
      - documenter « `systemctl restart` = reload » comme mécanisme officiel
        d'application d'un changement de config (déjà vrai et testé : drain
        des runs en vol, ancres de planning persistées, fenêtre encore
        ouverte ré-ouverte au redémarrage)
      - option future `stacks_dir = "/etc/plico/stacks.d"` : un fichier par
        stack contenant uniquement des blocs `[[stack]]` complets,
        concaténés puis validés globalement **fail-closed** — PAS de
        surcharge du global par fichier (l'héritage global→stack existe
        déjà dans `applyDefaults`). À faire seulement si le besoin
        d'automatisation multi-hôtes se matérialise
- [x] **Multi-notifiers** (F31–F33) : ntfy + webhook générique (Teams/Google
      Chat, `[[webhook]]` répétable) + SMTP ; filtrage `events` par canal —
      défaut orienté échecs, `deploy_success`/`deploy_queued`/`deploy_start`
      opt-in, `"all"` supporté ; 2 nouveaux événements : `window_missed`
      (fenêtre planifiée sans run — le scheduler notifie enfin) et
      `git_sync_failed` (N échecs git consécutifs, `git_sync_alert_after`,
      une alerte par panne) ; notifications validées de bout en bout dans le
      smoke test (capteur HTTP local, stderr du hook inclus, zéro secret)
- [x] **Heartbeat de liveness** (F36, redéfini) : un heartbeat **global** (pas
      par stack) en dead-man's switch — `[heartbeat] url + interval`, GET
      régulier tant que le daemon est sain (même prédicat que `/healthz`,
      partagé via `api.Healthy`), silence sinon → le moniteur alerte sur
      l'absence. Sortant (traverse NAT/firewall), up-only, cadence découplée
      du polling. Un échec de déploiement ne coupe pas le battement (rôle des
      notifiers). Le F36 « par stack, en fin de déploiement » est abandonné
      (déploiements sporadiques ⇒ faux heartbeat ; suivi par stack délégué au
      monitoring externe de l'opérateur).

## 🔭 v1.x — Combler l'écart doco-cd (à la carte, dans cet ordre)

- [x] **`path` par stack (monorepo)** : `path` pointe un sous-répertoire du
      repo comme racine de contenu (compose + son cwd, hooks `.deploy/`, sops).
      Détection de changement **scopée au sous-dossier** (`git diff --name-only
      old..new -- <path>`) : un commit ne touchant que `a/` ne redéploie pas
      `b/` — sans quoi le HEAD du repo, commun aux stacks, redéploierait les 5.
      Fail-open si le diff échoue, court-circuité par `--force` et au premier
      déploiement, SHA préservé si filtré. **Un clone par stack conservé** (pas
      le clone partagé de doco-cd et sa dette de concurrence repo+ref) : la
      duplication disque est négligeable en mono-opérateur.
- [x] **Détection de dérive (« reconciliation-lite »)** : re-check périodique
      (`drift_interval`, défaut 2m, actif par défaut) de `compose ps` des stacks
      déployées → `drift_detected` sur régression, `drift_resolved` à la reprise
      (dédup une alerte par épisode). **Pas de remédiation automatique** :
      backup + alerte + humain, toujours (contrairement à Flux/Argo qui
      ré-appliquent). Passe scheduler **indépendante** de la machine à états des
      fenêtres. **Cut minimal assumé** : signal = `assess.bad` (unhealthy / dead
      / exited≠0) uniquement ; le stop manuel (`exited 0`) et la stack descendue
      (0 service) sont hors périmètre (indistinguables d'un one-shot) — cut 2
      « ensemble de services attendu » si besoin un jour.
- [x] **Manifeste de déploiement côté repo (`.plico.toml`)** — recette
      NON-sensible dans le dépôt (`.plico.toml` ou dossier `.plico/`), lue au SHA
      déployé, serveur minimal. Frontière de confiance stricte : bootstrap/secrets
      (repo, auth, base_dir, env_passthrough, sops_mode, schedule) restent
      serveur ; **le serveur surcharge le repo** ; `ignore_manifest` = kill-switch.
      **Phase 1 faite** : infra manifeste + **options compose fines** (`profiles`,
      `env_files`, `remove_orphans`, args `up`, `compose_file`) — remplace l'ancien
      item « options compose ». **Phase 2 faite** : `[sops]` (env chiffrés déclarés
      dans le repo) + hooks pré/post **multiples ordonnés** (pré = gate bloquante,
      post = non-bloquant ; fallback sur `.deploy/*.sh`). **Phase 3 faite** :
      `[secrets]` — fichiers sops déchiffrés vers un tmpfs plico-contrôlé exposé en
      `PLICO_SECRETS_DIR` pour bind-mount (`.enc` retiré du nom, `0644` dans un
      dossier `0700` **isolé par UID** `/dev/shm/plico-<uid>`, recréé à chaque
      déploiement, Linux-only, caveat reboot). Tous les hooks/fichiers plico
      vivent sous **`.plico/`** (défaut `.plico/pre-deploy.sh`/`post-deploy.sh`,
      plus `.deploy/` — un `.deploy/` de l'utilisateur ne peut plus être
      confondu). Validé bout-en-bout sur une VM réelle **et** dans le smoke CI
      (env + fichier chiffré + hooks pré/post, zéro clair sur disque persistant).
- [x] **Hooks en couches** — hooks **globaux opérateur** (`[hooks].pre_deploy`/
      `post_deploy`, chemins absolus serveur) joués sur **chaque** stack **en
      plus** des hooks du repo (« backup sacré » qui survit à un repo qui
      l'oublie/le remplace). Ordre : `global pre → repo pre → deploy → repo post
      → global post`. Opt-out par stack : `global_hooks=false` (couper le
      global), `repo_hooks=false` (ignorer les hooks du repo, plus fin
      qu'`ignore_manifest`). `--skip-pre --force` saute **tout** le pré (échappatoire
      opérateur). **L2** (hooks serveur par stack) différé, non prioritaire.
- [ ] **`plico healthcheck`** : sous-commande qui sonde son propre /healthz
      (HEALTHCHECK Docker, watchdog systemd)
- [ ] **`/metrics` Prometheus** : `deployments_total`, `deploy_errors_total`,
      `poll_duration_seconds`, `deployments_active`… (nommage inspiré de
      doco-cd)
- [ ] **Renovate/Dependabot** sur le repo (deps Go + versions mise épinglées)
- [ ] Clone shallow (`--depth 1`) en option ; `ref` = tag ou SHA épinglé
- [x] **Auth registry natif (`[registry.auths]`)** — analogue de `[git.auths]` :
      credentials de registry par hôte via `${ENV}`, **jamais écrits sur disque**.
      Implémenté via un **credential helper** `docker-credential-plico` (miroir
      strict de l'askpass git dans `cmd/plico/main.go`) : plico écrit un
      `DOCKER_CONFIG` jetable contenant seulement le *routage* `credHelpers`
      (aucun secret), et le helper résout le token à la demande en relisant la
      config (`config.LoadRegistryAuths`). Normalisation Docker Hub
      (`docker.io` → `https://index.docker.io/v1/`). **Opt-in** : sans
      `[registry.auths]`, `DOCKER_CONFIG` n'est pas touché (délégation à l'hôte
      inchangée). **Contrat assumé** (documenté) : dès qu'une entrée existe,
      plico devient la source de vérité pour ses pulls — le `~/.docker/
      config.json` de l'hôte n'est pas consulté (pas de fusion en v1). `package
      internal/registryauth`.

## 🔒 Durcissement sécurité (issu de l'analyse concurrentielle, juillet 2026)

Acté, pas encore implémenté. Modèle de menace : hôte Docker mono-opérateur (ou
petite équipe), opérateur de confiance, le dépôt git suivi est le plan de
contrôle. Deux faits structurels sont assumés et non « corrigeables » (le
groupe `docker` ≈ root ; le contenu du dépôt = code de confiance) — les items
ci-dessous réduisent le rayon de souffle **sans toucher à la thèse
« orchestrer des CLI matures »**. Ordonnés par levier.

- [ ] **Vérifier la signature du commit/tag avant checkout** — levier le plus
      haut. Aujourd'hui le SHA résolu prouve *quel* commit, pas *qui* l'a
      écrit ; un push sur la branche suivie est déployé sans vérification
      d'auteur. Vérif OpenPGP/SSH via `git verify-commit`/`verify-tag` contre
      un trousseau de clés autorisées configuré par stack, refus fail-closed
      si absent/invalide. C'est le seul vrai emprunt Argo/Flux (`spec.verify`)
      qui a du sens hors Kubernetes, et il coupe la voie d'attaque dominante
      (repo compromis → hook → clé age + socket Docker).
- [x] **Scoper l'environnement des sous-processus (hooks) à une allowlist**
      (fait). Les hooks tournent avec `CleanEnv` (execx) : baseline sûre
      (PATH/HOME/locale/DOCKER_*) + `DEPLOY_*` uniquement ; les secrets du
      démon (`SOPS_AGE_KEY_FILE`, tokens ntfy/SMTP/git) sont retenus.
      Soupape `env_passthrough` global + par stack (additif, union), noms de
      variables validés (pas `KEY=VALUE`). `SSH_AUTH_SOCK` hors baseline
      (opt-in). git/sops/compose intouchés (gardent `os.Environ()`). Prouvé
      de bout en bout par le smoke test (clé age retenue, passthrough
      visible). Rupture documentée dans le README § hooks.
- [ ] **Releases signées** : cosign + provenance SLSA + SBOM signé. Aujourd'hui
      `checksums.txt` vient de la *même* release GitHub (TOFU sur GitHub+TLS,
      pin `--sha256` opt-in seulement) — sous la barre supply-chain que plico
      revendique. Réalisable pour un binaire Go mono-mainteneur.
- [ ] **Attribution par appelant sur le socket** : lire `SO_PEERCRED` et
      journaliser l'uid de l'appelant des actions mutantes (`deploy-now`,
      `check-now`). Trivial ; comble le trou forensique dès qu'il y a des
      `--operator`.
- [ ] **Validations de config défensives** : refuser (ou au moins avertir sur)
      un `health.listen` non-loopback (évite d'exposer sans auth les noms de
      stacks/SHA/topologie), et refuser un endpoint de notification `http://`
      porteur d'un token bearer (fuite en clair).

## 🧭 v1.y — Politiques de déploiement, rollback, historique, plico web

Spec issue de la mise en production de Fairzone (portainer, v0.2.0). Ordre
validé : petites corrections → politiques → rollback/gel → historique → web
(lecture puis actions) → snapshots. Rien n'est codé avant le ticket
correspondant.

**Positionnement.** Plico = déployer des stacks Compose sans risque :
*(snapshot) → deploy → verify → rollback*. La sauvegarde n'est ni obligatoire
ni le cœur du pitch : les hooks sont un mécanisme général (backup, dump,
migration, maintenance, précondition), la sauvegarde n'en est qu'un exemple.
README et docs à réaligner sur ce point.

### Étape 0 — petites corrections

- [x] **T0.1 Socket par défaut** : `/run/plico/plico.sock` sous Linux, comme
      l'installeur et le service systemd. Aujourd'hui `config.go` place
      `plico.sock` sous `base_dir`, donc dans `/opt/docker` au milieu des
      clones (constaté en prod). Test de la valeur par défaut.
- [ ] **T0.2 Sparse checkout monorepo** : cône sur `path` +
      `--filter=blob:none`. Acceptation : la détection par chemin reste exacte
      sur un clone partiel, sans télécharger tout le dépôt à chaque tick.
- [ ] **T0.3 Guide backup hook** (doc) : exemple réel (export applicatif à
      chaud, repli copie de volume à froid, vérification de l'en-tête SQLite,
      `umask 077`, rotation, premier déploiement sans conteneur ni volume).
- [ ] **T0.4 Accès opérateur aux logs et sauvegardes** : `plico logs --stack x`
      via le socket (tampon borné des runs), et dossier de sauvegardes lisible
      par le groupe `plico`. Le mode 0700 vient du hook côté dépôt : à traiter
      dans le guide ou le hook, pas dans le démon.
- [ ] **T0.5 Promotion staging → prod** (doc) : hook post-deploy de staging qui
      déclenche la promotion (commit ou branche). Faisable tel quel.

### Étape 1 — politiques `auto` / `manual`

- [ ] **T1.1** Champ `policy` par stack, défaut global (surcharge comme
      `schedule`). Dans les deux cas l'accès git est en **lecture seule**.
- [ ] **T1.2** `auto` (défaut, comportement actuel) : git change → déploiement.
      L'approbation éventuelle se fait en amont (PR/fusion sur la forge).
- [ ] **T1.3** `manual` : fetch + diff, `deploy_queued` une fois par révision,
      puis `plico sync --stack x`. Réutilise le chemin `check` hors fenêtre.
- [ ] **Décision** : `sync` **ignore la fenêtre**. C'est une intention humaine
      explicite : loud et notifiée comme `deploy-now`. La fenêtre continue de
      s'appliquer à `auto`.

### Étape 2 — rollback et gel

- [ ] **T2.1** `plico rollback --stack x [--to rev]` : redéploie la dernière
      révision réussie (ou celle donnée) depuis l'historique, en repassant par
      le pre-hook (gate) et la vérification.
- [ ] **T2.2** Le gel ne demande pas un état nouveau : un rollback en `auto`
      force la stack en `manual`, persisté ; `resume` la repasse en `auto`.
      Réutilise le mécanisme de l'étape 1 (une seule machine d'états).
- [ ] **T2.3** `resume` refuse si HEAD git est la révision qui a échoué, sauf
      `--force`.
- [ ] **T2.4** `on_verify_failure = notify | rollback`, défaut `notify`. **Jamais
      de restauration automatique des données** : remettre une ancienne image
      après une migration peut casser l'application, et restaurer un volume perd
      les écritures postérieures au snapshot. Restauration des données = commande
      manuelle confirmée, plus tard.

### Étape 3 — historique

- [ ] **T3.1** Journal append-only borné (`history.jsonl`, plafond de taille),
      **séparé de `state.json`** (réécrit en entier à chaque `Put`). Champs :
      révision, date, déclencheur (git / sync / rollback / deploy-now), résultat,
      durée, snapshot éventuel.
- [ ] **T3.2** `plico history --stack x`, et source du `rollback` sans argument.

### Étape 4 — plico web

Interface **Svelte compilée et embarquée dans le binaire** (`go:embed`), sans
Node à l'exécution ni CDN. Le modèle d'embarquement d'agent à reprendre de
**plakkar** reste à préciser (voir « Points ouverts »).

- [ ] **T4.1 Lecture seule** : écoute en loopback par défaut, accès par tunnel
      SSH ou VPN. Pas d'écoute non-loopback sans authentification (ticket séparé).
      Contenu : stacks, état, révision déployée vs git, en attente, historique,
      snapshots, derniers logs de déploiement. `plico web` affiche l'URL.
- [ ] **T4.2 Actions** : `sync`, `rollback`, `resume` exactement comme le CLI,
      via le même socket API, sans nouveau privilège. Pas d'écriture HTTP tant
      que CSRF et authentification ne sont pas traités.

### Étape 5 — snapshot intégré (optionnel)

- [ ] **T5.1** `snapshot_volumes = true` : arrêt propre de la stack (ou des
      services listés), tar des **volumes nommés** du projet, redémarrage via le
      déploiement. Bind mounts uniquement s'ils sont déclarés explicitement.
      Coupure proportionnelle à la taille : le hook (dump à chaud) reste la voie
      recommandée. Pas de restic intégré : l'envoi hors site reste un hook.
      À faire après les étapes 1 à 3 (même périmètre que `decommission`).

### Étape 6 — retour d'expérience de l'installation Fairzone (documentation)

Constats d'une première installation réelle de v0.2.0 sur portainer. Les
tickets D1, D3, D4 et D5 sont de la doc ; D2 est le seul qui touche au code.

- [ ] **D1 Jetons (doc)** : `docs/concepts/authentication.md`. Séparer les deux
      jetons et expliquer pourquoi : GHCR exige un jeton classic avec
      `read:packages` seul ; git se contente d'un jeton fine-grained
      `Contents: read` sur un seul dépôt. Remplacer les exemples `ghp_xxx`
      ambigus. À confirmer dans la doc GitHub avant publication.
- [ ] **D2 Vérifier les accès** : `plico validate` contrôle la syntaxe et la
      présence des jetons, pas qu'ils fonctionnent. Court terme : une étape
      « vérifier les accès » dans `getting-started/installation.md`. Plus tard :
      `plico validate --online` (opt-in, réseau) qui fait un `ls-remote` par
      dépôt et une connexion au registre, sans jamais afficher les secrets.
- [ ] **D3 Reprendre une stack lancée à la main** : section de migration (à
      côté de `moving-stateful-stacks.md`). Arrêter le projet compose existant ;
      traiter le conflit de `container_name` ; garder les données en fixant le
      nom du volume (`name:`) ou en le déclarant `external: true` ; rappeler que
      le nom du projet compose vient du nom de la stack ; ranger l'ancien clone
      et l'ancienne image.
- [ ] **D4 Outils de mise à jour automatique** : Watchtower, Diun en mode
      `update`, etc. contredisent l'image épinglée par plico s'ils surveillent
      tous les conteneurs. Note à ajouter : exclure les conteneurs gérés (label
      Watchtower à vérifier dans sa doc) ou ne lancer ces outils qu'en mode
      notification.
- [ ] **D5 Emplacement des sauvegardes** : les hooks tournent avec
      `HOME=/var/lib/plico` (à confirmer dans l'unité systemd d'`install.sh`).
      Une sauvegarde écrite dans `$HOME/backups` finit dans
      `/var/lib/plico/backups`, lisible par l'utilisateur `plico` seulement.
      Documenter `sudo ls -l /var/lib/plico/backups/<stack>` et une restauration
      type. Recoupe T0.4 : à traiter ensemble.

Ordre suggéré : D1 et D5 (doc seule, D5 partiellement couvert par T0.4), puis D3
et D4, puis D2 en dernier.

### Hors périmètre de cette spec

- **Hub central multi-agents** (agents en connexion sortante, mTLS, hub limité à
  sync/rollback/resume/view) : **reporté** tant que les étapes 2 à 4 ne servent
  pas au quotidien sur plusieurs serveurs. Principe si un jour : agents → hub,
  jamais l'inverse ; aucune commande arbitraire ; agents autonomes si le hub
  tombe.
- **Approbation par fusion git faite par plico** : écarté. Il faudrait des jetons
  en écriture sur chaque dépôt ; l'approbation reste dans la forge.

### Points ouverts

- **Modèle d'agent « plakkar » pour plico web** : à préciser (lien ou
  description) avant de figer T4.
- **Passation de stacks avec données entre hôtes** : reste manuelle, voir
  `docs/operations/moving-stateful-stacks.md`.

## 🌅 v2+ — Plus tard, peut-être

- [ ] **Podman** : nouvelle implémentation de l'interface `compose.Runtime`
      (prévue pour, rien d'autre à toucher)
- [ ] Rollback données assisté (restic restore guidé — jamais automatique)
- [ ] Image conteneur officielle (en assumant les compromis socket/volume)
- [ ] Quiesce standardisé avant dump (label/convention), si le besoin émerge
      des hooks réels

## 🚫 Hors périmètre — décisions, pas des oublis

| Écarté | Pourquoi |
|---|---|
| **Webhooks** | Pull-only assumé : sans rolling deploy, l'instantanéité n'apporte rien ; la fenêtre de déploiement est le vrai besoin |
| **Swarm** | Abandonné en amont, aucune nouveauté — aucun intérêt |
| **Reconciliation événementielle** (events Docker → redeploy auto) | Complexité forte, contraire à la philosophie backup + alerte + humain ; la détection de dérive en couvre l'essentiel |
| **Auto-discovery de stacks** | Magique ; tout doit être explicite dans la config |
| **Build d'images** | C'est le travail d'une CI, pas d'un déployeur |
| **Sources OCI, providers de secrets externes** (Vault, 1Password…) | sops + age suffisent ; chaque provider est une surface de maintenance |
| **Zéro-downtime dans plico** | Si nécessaire un jour : blue-green derrière Traefik/Caddy, orchestré par les hooks pre/post-deploy existants — hors du binaire |
| **SIGHUP (reload à chaud, F22)** | `systemctl restart` fait déjà tout, correctement : drain des runs en vol, ancres persistées, fenêtre ouverte ré-ouverte — durement acquis (3 rounds de revue). Rejouer cette logique en process vivant (stacks retirées pendant un run, schedule modifié fenêtre ouverte…) = la partie la plus délicate du code, pour un gain nul avec un poller à 60 s |
| **Deep-merge config.d (F21)** | L'héritage global→stack existe nativement (`applyDefaults` : schedule, window, check, hook_timeout) ; la sémantique de fusion scalaire/map/tableau + champs protégés est le point de complexité documenté de doco-cd. À l'échelle de quelques stacks, un seul fichier reste lisible ; si besoin un jour : `stacks_dir` concaténé sans merge (cf. v1) |
| **Stack invalide ignorée + alerte (F23)** | Contraire à « échouer bruyamment » : une stack silencieusement non gérée (alerte ratée = fenêtres manquées, ancre qui dérive) est pire qu'un daemon qui **refuse de démarrer** avec un message précis. Le filet est `plico validate` avant restart |

## Mémo sécurité (contexte, pas une tâche)

Le « jamais en clair sur disque » couvre le périmètre plico (base_dir,
worktrees, logs — ce que restic sauvegarde). Les valeurs interpolées vivent
ensuite dans la config des conteneurs (`/var/lib/docker`, `docker inspect`) :
propriété inhérente à l'injection par variables d'environnement, commune à
tous les outils du genre. Au reboot, `unless-stopped` **redémarre** les
conteneurs avec leur config existante — ni sops, ni la clé age, ni plico ne
sont sollicités ; la clé n'est nécessaire qu'au prochain déploiement.
