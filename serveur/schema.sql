-- Silvarô SIRH : schéma, rôles et règles d'accès (RLS)
-- Rejouable : supprime puis recrée le schéma applicatif (pas les comptes).
create schema if not exists sirh;
drop table if exists sirh.audit_log, sirh.doc_requests, sirh.documents, sirh.delegations, sirh.heures_sup,
  sirh.absences, sirh.employees_private, sirh.employees, sirh.settings, sirh.stats cascade;

create table sirh.employees(
  id text primary key, prenom text not null, nom text not null, sexe text, dept text, site text, poste text,
  csp text, contrat text, temps text, entree date, manager text references sirh.employees(id), email text unique, cp numeric);
create table sirh.employees_private(id text primary key references sirh.employees(id) on delete cascade, naissance date, salaire numeric);
create table sirh.absences(
  id bigserial primary key, type text not null default 'CP', emp text not null references sirh.employees(id),
  debut date not null, fin date not null, pm boolean default false, am boolean default false, nb numeric not null,
  comment text default '', statut text not null, cree date not null default current_date, par text default '', motif text default '', past boolean default false,
  check (fin >= debut), check (statut in ('En attente','Validée','Refusée','Annulée')), check (type in ('CP','RTT','TT','EM','FOR','MAL')));
create table sirh.heures_sup(
  id bigserial primary key, emp text not null references sirh.employees(id), date date not null, h numeric not null check (h > 0 and h <= 8),
  motif text not null, statut text not null, par text default '', cree date not null default current_date, mot text default '',
  check (statut in ('En attente','Validée','Refusée')));
create table sirh.delegations(
  id bigserial primary key, from_emp text not null references sirh.employees(id), to_emp text not null references sirh.employees(id),
  debut date not null, fin date not null, cree date not null default current_date, rev boolean default false, check (fin >= debut), check (from_emp <> to_emp));
create table sirh.documents(
  id bigserial primary key, emp text not null references sirh.employees(id), cat text not null, t text not null, d date not null,
  exp date, by_emp text, rib boolean default false, file text, gen text);
create table sirh.doc_requests(id bigserial primary key, emp text not null references sirh.employees(id), t text not null, cree date not null default current_date, statut text not null default 'En attente');
create table sirh.settings(k text primary key, v jsonb not null);
create table sirh.stats(k text primary key, v jsonb not null);
create table sirh.audit_log(id bigserial primary key, ts text not null, actor text default '', act text not null, target text default '', detail text default '');
create index on sirh.absences(emp); create index on sirh.heures_sup(emp); create index on sirh.employees(manager); create index on sirh.audit_log(ts desc);

-- ---------- identité de l'utilisateur connecté (app_metadata, non modifiable par lui) ----------
create or replace function sirh.me() returns text language sql stable as $$ select coalesce(auth.jwt()->'app_metadata'->>'emp','') $$;
create or replace function sirh.has_role(r text) returns boolean language sql stable as $$
  select coalesce((auth.jwt()->'app_metadata'->'roles') ? r, false) $$;
create or replace function sirh.is_staff() returns boolean language sql stable as $$ select sirh.has_role('rh') or sirh.has_role('admin') $$;
-- fonctions "security definer" : lisent la hiérarchie sans repasser par les règles (évite la récursion)
create or replace function sirh.mgr_of(e text) returns text language sql stable security definer set search_path = sirh as $$ select manager from employees where id = e $$;
create or replace function sirh.dept_of(e text) returns text language sql stable security definer set search_path = sirh as $$ select dept from employees where id = e $$;
create or replace function sirh.delegators() returns setof text language sql stable security definer set search_path = sirh as $$
  select from_emp from delegations where to_emp = sirh.me() and not rev and debut <= current_date and fin >= current_date $$;
-- peut voir les données RH (contrat, absences…) de e
create or replace function sirh.can_see(e text) returns boolean language sql stable security definer set search_path = sirh as $$
  select sirh.is_staff() or e = sirh.me() or sirh.mgr_of(e) = sirh.me() or sirh.mgr_of(e) in (select sirh.delegators())
      or (sirh.has_role('direction') and (sirh.dept_of(sirh.me()) = 'Direction' or sirh.dept_of(e) = sirh.dept_of(sirh.me()))) $$;
-- peut décider (valider / refuser) pour e
create or replace function sirh.can_decide(e text) returns boolean language sql stable security definer set search_path = sirh as $$
  select sirh.has_role('admin') or (e <> sirh.me() and (sirh.mgr_of(e) = sirh.me() or sirh.mgr_of(e) in (select sirh.delegators()))) $$;

alter table sirh.employees enable row level security; alter table sirh.employees_private enable row level security;
alter table sirh.absences enable row level security; alter table sirh.heures_sup enable row level security;
alter table sirh.delegations enable row level security; alter table sirh.documents enable row level security;
alter table sirh.doc_requests enable row level security; alter table sirh.settings enable row level security;
alter table sirh.stats enable row level security; alter table sirh.audit_log enable row level security;

-- salariés : fiche complète si droit ; l'annuaire passe par la vue sirh.annuaire
create policy emp_read on sirh.employees for select to authenticated using (sirh.can_see(id));
create policy priv_read on sirh.employees_private for select to authenticated using (id = sirh.me() or sirh.is_staff());
create or replace view sirh.annuaire as select id, prenom, nom, sexe, dept, site, poste, manager, email from sirh.employees;

-- absences
create policy abs_read on sirh.absences for select to authenticated using (sirh.can_see(emp));
create policy abs_ins on sirh.absences for insert to authenticated with check (
  (emp = sirh.me() and statut = 'En attente' and type <> 'MAL') or (sirh.is_staff() and type = 'MAL' and statut = 'Validée') or sirh.has_role('admin'));
create policy abs_cancel on sirh.absences for update to authenticated using (emp = sirh.me() and statut = 'En attente') with check (emp = sirh.me() and statut = 'Annulée');
create policy abs_decide on sirh.absences for update to authenticated using (statut = 'En attente' and sirh.can_decide(emp))
  with check (statut in ('Validée','Refusée') and sirh.can_decide(emp) and (par = sirh.me() or sirh.has_role('admin')));
create policy abs_admin on sirh.absences for all to authenticated using (sirh.has_role('admin')) with check (sirh.has_role('admin'));
-- absences des collègues : sans le motif ni le type sensible (maladie, enfant malade)
create or replace view sirh.absences_equipe as
  select a.id, a.emp, a.debut, a.fin, a.pm, a.am, a.statut, case when a.type in ('MAL','EM') then 'ABS' else a.type end as type, a.nb
  from sirh.absences a join sirh.employees e on e.id = a.emp
  where a.statut in ('Validée','En attente') and e.manager = sirh.mgr_of(sirh.me()) and a.emp <> sirh.me();

-- heures supplémentaires
create policy hs_read on sirh.heures_sup for select to authenticated using (sirh.can_see(emp));
create policy hs_ins on sirh.heures_sup for insert to authenticated with check ((emp = sirh.me() and statut = 'En attente' and date <= current_date) or sirh.has_role('admin'));
create policy hs_decide on sirh.heures_sup for update to authenticated using (statut = 'En attente' and sirh.can_decide(emp))
  with check (statut in ('Validée','Refusée') and sirh.can_decide(emp) and (par = sirh.me() or sirh.has_role('admin')));
create policy hs_admin on sirh.heures_sup for all to authenticated using (sirh.has_role('admin')) with check (sirh.has_role('admin'));

-- garde-fou : une décision ou une annulation ne modifie que le statut (et l'auteur, le motif) ; dates et durée sont figées
create or replace function sirh.guard_abs() returns trigger language plpgsql as $$
begin
  if coalesce(auth.jwt()->>'role','') = 'service_role' or sirh.has_role('admin') then return new; end if;
  if (new.emp, new.type, new.debut, new.fin, new.pm, new.am, new.nb, new.cree, new.comment) is distinct from (old.emp, old.type, old.debut, old.fin, old.pm, old.am, old.nb, old.cree, old.comment)
    then raise exception 'Seul le statut d''une demande peut être modifié'; end if;
  return new;
end $$;
create trigger abs_guard before update on sirh.absences for each row execute function sirh.guard_abs();
create or replace function sirh.guard_hs() returns trigger language plpgsql as $$
begin
  if coalesce(auth.jwt()->>'role','') = 'service_role' or sirh.has_role('admin') then return new; end if;
  if (new.emp, new.date, new.h, new.motif, new.cree) is distinct from (old.emp, old.date, old.h, old.motif, old.cree)
    then raise exception 'Seul le statut d''une déclaration peut être modifié'; end if;
  return new;
end $$;
create trigger hs_guard before update on sirh.heures_sup for each row execute function sirh.guard_hs();

-- délégations
create policy del_read on sirh.delegations for select to authenticated using (from_emp = sirh.me() or to_emp = sirh.me() or sirh.is_staff());
create policy del_ins on sirh.delegations for insert to authenticated with check (from_emp = sirh.me() or sirh.has_role('admin'));
create policy del_upd on sirh.delegations for update to authenticated using (from_emp = sirh.me() or sirh.has_role('admin')) with check (from_emp = sirh.me() or sirh.has_role('admin'));

-- documents : catégories selon le rôle (le manager ne voit que Carrière et Formation)
create policy doc_read on sirh.documents for select to authenticated using (
  emp = sirh.me() or sirh.is_staff() or (sirh.can_see(emp) and cat in ('carriere','formation')));
create policy doc_ins on sirh.documents for insert to authenticated with check (
  (sirh.is_staff() and cat <> 'paie') or (emp = sirh.me() and rib and cat = 'admin'));
create policy dreq_read on sirh.doc_requests for select to authenticated using (emp = sirh.me() or sirh.is_staff());
create policy dreq_ins on sirh.doc_requests for insert to authenticated with check (emp = sirh.me() and statut = 'En attente');
create policy dreq_upd on sirh.doc_requests for update to authenticated using (sirh.is_staff()) with check (sirh.is_staff());

-- paramètres et statistiques
create policy set_read on sirh.settings for select to authenticated using (true);
create policy set_write on sirh.settings for all to authenticated using (sirh.is_staff()) with check (sirh.is_staff());
create policy stats_read on sirh.stats for select to authenticated using (sirh.is_staff() or sirh.has_role('direction'));

-- journal d'audit : chacun écrit en son nom, seuls RH et admin lisent ; personne ne modifie ni ne supprime
create policy log_ins on sirh.audit_log for insert to authenticated with check (actor = sirh.me() or sirh.has_role('admin'));
create policy log_read on sirh.audit_log for select to authenticated using (sirh.is_staff());

-- échec de connexion : seule écriture possible sans être connecté, limitée
create or replace function sirh.log_failed_login(mail text) returns void language plpgsql security definer set search_path = sirh as $$
begin
  if (select count(*) from audit_log where act = 'Échec de connexion' and ts > to_char(now() at time zone 'Europe/Paris' - interval '1 minute','YYYY-MM-DD"T"HH24:MI')) < 30 then
    insert into audit_log(ts, actor, act, target, detail) values (to_char(now() at time zone 'Europe/Paris','YYYY-MM-DD"T"HH24:MI'), '', 'Échec de connexion', '', left(coalesce(mail,''), 80));
  end if;
end $$;

grant usage on schema sirh to anon, authenticated, service_role;
grant select, insert, update on all tables in schema sirh to authenticated;
grant select on sirh.annuaire, sirh.absences_equipe to authenticated;
grant all on all tables in schema sirh to service_role;
grant usage, select on all sequences in schema sirh to authenticated, service_role;
grant execute on function sirh.log_failed_login(text) to anon, authenticated;
revoke delete on all tables in schema sirh from authenticated;
grant delete on sirh.absences, sirh.heures_sup to authenticated; -- encadré par la règle admin uniquement

-- ---------- remise à zéro de la démo ----------
create table if not exists sirh.seed(k text primary key, v jsonb not null, ts timestamptz default now());
alter table sirh.seed enable row level security;
-- recharge les données de démo depuis le dernier jeu calculé (admin ou clé de service)
create or replace function sirh.reset_from_seed() returns text language plpgsql security definer set search_path = sirh as $$
declare s jsonb;
begin
  if not (sirh.has_role('admin') or coalesce(auth.jwt()->>'role','') = 'service_role') then raise exception 'Réservé à l''administratrice'; end if;
  select v into s from seed where k = 'demo'; if s is null then raise exception 'Aucun jeu de démo'; end if;
  truncate absences, heures_sup, delegations, documents, doc_requests, audit_log restart identity;
  delete from settings where true;
  insert into absences select * from jsonb_populate_recordset(null::absences, s->'absences');
  insert into heures_sup select * from jsonb_populate_recordset(null::heures_sup, s->'heures_sup');
  insert into delegations select * from jsonb_populate_recordset(null::delegations, s->'delegations');
  insert into doc_requests select * from jsonb_populate_recordset(null::doc_requests, s->'doc_requests');
  insert into audit_log(ts, actor, act, target, detail) select ts, actor, act, target, detail from jsonb_populate_recordset(null::audit_log, s->'audit_log');
  perform setval(pg_get_serial_sequence('sirh.absences','id'), greatest(1,(select coalesce(max(id),0) from absences)));
  perform setval(pg_get_serial_sequence('sirh.heures_sup','id'), greatest(1,(select coalesce(max(id),0) from heures_sup)));
  perform setval(pg_get_serial_sequence('sirh.delegations','id'), greatest(1,(select coalesce(max(id),0) from delegations)));
  perform setval(pg_get_serial_sequence('sirh.doc_requests','id'), greatest(1,(select coalesce(max(id),0) from doc_requests)));
  return 'ok ' || (select ts from seed where k = 'demo');
end $$;
-- enregistre un nouveau jeu de démo (clé de service uniquement) puis l'applique
create or replace function sirh.store_seed(payload jsonb) returns text language plpgsql security definer set search_path = sirh as $$
begin
  if coalesce(auth.jwt()->>'role','') <> 'service_role' then raise exception 'Clé de service requise'; end if;
  insert into seed(k, v, ts) values ('demo', payload, now()) on conflict (k) do update set v = excluded.v, ts = now();
  return sirh.reset_from_seed();
end $$;
revoke all on function sirh.reset_from_seed(), sirh.store_seed(jsonb) from public, anon;
grant execute on function sirh.reset_from_seed() to authenticated, service_role;
grant execute on function sirh.store_seed(jsonb) to service_role;
