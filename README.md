# Silvarô SIRH

Démo d'un SIRH pour une entreprise fictive : Silvarô, fabricant de mobilier d'environ 460 salariés, avec des sites à Lyon, Saint-Étienne et Valence. Le nom vient de *silva*, la forêt en latin, et du Rhône.

**Démo en ligne : https://sirh.noemie-victor.fr**. Les comptes de démonstration sont affichés sur la page de connexion.

## Fonctionnalités

- **Connexion** : comptes individuels, avec des rôles déduits du poste (salarié, manager, RH, direction, administratrice).
- **Absences** : congés payés, RTT, télétravail, enfant malade, formation, arrêt maladie.
- **Circuit de validation** : décision du manager, délégation à un autre manager.
- **Heures supplémentaires** : majorations à 25 % et 50 %, suivi du contingent annuel.
- **Dossier documentaire** : génération et téléchargement des PDF.
- **Planning** et **tableau de bord GTA**.
- **Pilotage RH** et **paramétrage** des règles de gestion.
- **Journal d'audit**.
- **Pour l'administratrice** : contrôles de cohérence des données, et suivi des campagnes de recette.

## Architecture

- **Site** : HTML, CSS et JavaScript, sans framework. Il est servi par nginx dans un conteneur déployé avec Coolify sur un VPS.
- **Serveur** : Supabase auto-hébergé sur le même VPS. Il fournit l'authentification et la base PostgreSQL.
- **Droits d'accès** (qui voit quoi, qui peut valider quoi) : appliqués par la base elle-même, avec des règles RLS (row-level security) et des déclencheurs, décrits dans `serveur/schema.sql`.
- **Règles de gestion** (dates, décompte des jours ouvrés et fériés, soldes, plafonds, télétravail, délégations, paramétrage) : vérifiées une seconde fois par la base, dans `serveur/regles.sql`. Une demande incohérente envoyée directement au serveur est refusée.
- **Journal d'audit** : rempli par la base elle-même, à chaque écriture. Personne ne peut y ajouter de ligne.
- **Connexion** : un compte est bloqué 60 secondes après 5 échecs, par un crochet du serveur d'authentification. Vider le navigateur ne lève pas ce blocage.
- **Données de démonstration** : recalculées chaque nuit à partir de la date du jour par `serveur/reset.py`.

## Équipe

- **Conception fonctionnelle, règles de gestion et cahier de recette** : Noémie Victor.
- **Développement** : assisté par IA (Claude).
- **Recette** : automatisée par un agent IA qui exécute le cahier de recette dans un navigateur, avec de vrais comptes, sur le serveur.

Toutes les données sont fictives.
