-- Silvarô SIRH : règles de gestion appliquées par la base (à jouer après schema.sql ; rejouable)
-- 1. contrôles des demandes (absences, heures sup., délégations, paramétrage)
-- 2. journal d'audit rempli par la base elle-même
-- 3. blocage de connexion après 5 échecs (crochet du serveur d'authentification)

-- ---------- outils ----------
create or replace function sirh.today() returns date language sql stable as $$ select (now() at time zone 'Europe/Paris')::date $$;
create or replace function sirh.stamp() returns text language sql stable as $$ select to_char(now() at time zone 'Europe/Paris','YYYY-MM-DD"T"HH24:MI') $$;
create or replace function sirh.seeding() returns boolean language sql stable as $$
  select coalesce(current_setting('sirh.seeding', true), '') = 'on' or coalesce(auth.jwt()->>'role','') = 'service_role' $$;
create or replace function sirh.def_cfg() returns jsonb language sql immutable as $$ select
  '{"rate":2.08,"start":5,"half":true,"notice":0,"maxReq":20,"advance":0,"pentecote":false,"rttCadre":10,"rttAM":6,"ttMax":2,"em":3,"hsCont":220,"riskSolde":10,"covCaces":2,"covElec":1,"covSst":1}'::jsonb $$;
create or replace function sirh.cfg() returns jsonb language sql stable security definer set search_path = sirh as $$
  select sirh.def_cfg() || coalesce((select v from settings where k = 'cfg'), '{}'::jsonb) $$;
-- libellés des règles (dans l'ordre de l'écran Paramétrage) et bornes
drop function if exists sirh.cfg_fields();
create or replace function sirh.cfg_fields() returns table(k text, l text, mi numeric, ma numeric, pos int, stp numeric) language sql immutable as $$ values
  ('rate','Acquisition mensuelle',0.5,3,1,0.01),('start','Début de la période de référence',0,11,2,1),('half','Demi-journées autorisées',null,null,3,null),
  ('notice','Délai de prévenance minimum',0,90,4,1),('maxReq','Maximum par demande',0,60,5,1),('advance','Avance sur solde autorisée',0,10,6,0.5),
  ('pentecote','Lundi de Pentecôte travaillé',null,null,7,null),('rttCadre','RTT des cadres',0,25,8,1),('rttAM','RTT des agents de maîtrise',0,25,9,1),
  ('ttMax','Télétravail par semaine',0,5,10,1),('em','Enfant malade',0,10,11,1),('hsCont','Contingent d''heures supplémentaires',0,450,12,1),
  ('riskSolde','Seuil de solde à risque',0,30,13,1),('covCaces','Caristes habilités présents',0,10,14,1),('covElec','Habilités électriques présents',0,10,15,1),
  ('covSst','Sauveteurs secouristes présents',0,5,16,1) $$;

-- mise en forme identique à l'écran : « 10 déc. 2026 », « 2,5 »
create or replace function sirh.fd(d date) returns text language sql immutable as $$
  select extract(day from d)::int || ' ' || (array['janv.','févr.','mars','avr.','mai','juin','juil.','août','sept.','oct.','nov.','déc.'])[extract(month from d)::int] || ' ' || extract(year from d)::int $$;
create or replace function sirh.num(n numeric) returns text language sql immutable as $$
  select replace(case when round(n,2) = trunc(n) then trunc(n)::text else rtrim(round(n,2)::text,'0') end, '.', ',') $$;
create or replace function sirh.tlabel(t text) returns text language sql immutable as $$
  select case t when 'CP' then 'Congés payés' when 'RTT' then 'RTT' when 'TT' then 'Télétravail' when 'EM' then 'Enfant malade' when 'FOR' then 'Formation' when 'MAL' then 'Arrêt maladie' else t end $$;
create or replace function sirh.per_txt(t text, a date, b date, nb numeric) returns text language sql immutable as $$
  select sirh.tlabel(t) || ' ' || case when a = b then 'le ' || sirh.fd(a) else 'du ' || sirh.fd(a) || ' au ' || sirh.fd(b) end || ' · ' || sirh.num(nb) || ' j' $$;
create or replace function sirh.full_name(e text) returns text language sql stable security definer set search_path = sirh as $$
  select prenom || ' ' || nom from employees where id = e $$;

-- jours fériés et jours ouvrés (mêmes règles que l'écran)
create or replace function sirh.easter(y int) returns date language plpgsql immutable as $$
declare a int := y % 19; b int := y / 100; c int := y % 100; d int := b / 4; e int := b % 4; f int := (b + 8) / 25; g int := (b - f + 1) / 3;
  h int := (19*a + b - d - g + 15) % 30; i int := c / 4; k int := c % 4; l int := (32 + 2*e + 2*i - h - k) % 7; m int := (a + 11*h + 22*l) / 451;
begin return make_date(y, (h + l - 7*m + 114) / 31, (h + l - 7*m + 114) % 31 + 1); end $$;
create or replace function sirh.is_holiday(d date, pent boolean) returns boolean language sql immutable as $$
  select to_char(d,'MM-DD') in ('01-01','05-01','05-08','07-14','08-15','11-01','11-11','12-25')
      or d = sirh.easter(extract(year from d)::int) + 1 or d = sirh.easter(extract(year from d)::int) + 39
      or (not pent and d = sirh.easter(extract(year from d)::int) + 50) $$;
create or replace function sirh.is_wd(d date, pent boolean) returns boolean language sql immutable as $$
  select extract(isodow from d) < 6 and not sirh.is_holiday(d, pent) $$;
create or replace function sirh.count_days(a date, b date, pm boolean, am boolean, pent boolean) returns numeric language sql immutable as $$
  select (select count(*) from generate_series(a, b, interval '1 day') g where sirh.is_wd(g::date, pent))::numeric
       - case when coalesce(pm,false) and sirh.is_wd(a, pent) then 0.5 else 0 end - case when coalesce(am,false) and sirh.is_wd(b, pent) then 0.5 else 0 end $$;

-- « voir en tant que » : l'écran de l'administratrice précise qui elle incarne (simple information pour le journal)
create or replace function sirh.view_as() returns text language sql stable security definer set search_path = sirh as $$
  select case when sirh.has_role('admin') then (select id from employees where id = nullif(current_setting('request.headers', true)::json->>'x-view-as', '')) end $$;
-- l'administratrice n'est dispensée des contrôles que lorsqu'elle agit en son nom propre
create or replace function sirh.admin_free() returns boolean language sql stable as $$ select sirh.has_role('admin') and sirh.view_as() is null $$;
create or replace function sirh.audit(act text, target text, detail text) returns void language sql security definer set search_path = sirh as $$
  insert into audit_log(ts, actor, act, target, detail)
  values (sirh.stamp(), sirh.me(), act, coalesce(target,''), coalesce(detail,'') || coalesce(' · en tant que ' || sirh.full_name(sirh.view_as()), '')) $$;
-- mention « par délégation de … » quand la décision ne vient pas du manager direct
create or replace function sirh.deleg_txt(e text) returns text language sql stable security definer set search_path = sirh as $$
  select case when m is not null and m <> who and exists(select 1 from delegations where from_emp = m and to_emp = who and not rev and debut <= sirh.today() and fin >= sirh.today())
    then ' · par délégation de ' || sirh.full_name(m) else '' end
  from (select sirh.mgr_of(e) m, coalesce(sirh.view_as(), sirh.me()) who) x $$;

-- ---------- 1. contrôles des demandes d'absence ----------
create or replace function sirh.check_abs() returns trigger language plpgsql security definer set search_path = sirh as $$
declare c jsonb := sirh.cfg(); pent boolean; t date := sirh.today(); n numeric; p employees; ov absences; dispo numeric; r numeric; wk record;
begin
  if sirh.seeding() or sirh.admin_free() then return new; end if;
  pent := (c->>'pentecote')::boolean;
  if new.fin < new.debut then raise exception 'La date de fin doit être après la date de début.'; end if;
  if new.type = 'MAL' then  -- saisi par les RH (règle d'accès) : décompte recalculé
    new.nb := sirh.count_days(new.debut, new.fin, false, false, pent); new.pm := false; new.am := false;
    new.past := new.debut < t; new.par := sirh.me(); new.cree := t; return new;
  end if;
  select * into p from employees where id = new.emp;
  new.par := ''; new.motif := ''; new.past := false; new.cree := t; new.comment := left(coalesce(new.comment,''), 500);
  if (new.pm or new.am) and not (c->>'half')::boolean then raise exception 'Les demi-journées ne sont pas autorisées (règle de l''entreprise).'; end if;
  if (new.pm or new.am) and new.type not in ('CP','RTT') then raise exception 'Les demi-journées ne concernent que les congés payés et les RTT.'; end if;
  if new.debut < t then raise exception 'Impossible de poser un congé sur une date passée.'; end if;
  if new.type <> 'EM' and (c->>'notice')::int > 0 and new.debut < t + (c->>'notice')::int then
    raise exception 'Les congés doivent être posés au moins % jours à l''avance (règle de l''entreprise).', c->>'notice'; end if;
  n := sirh.count_days(new.debut, new.fin, new.pm, new.am, pent);
  if n <= 0 then raise exception 'Cette période ne contient aucun jour ouvré à décompter.'; end if;
  if new.nb is distinct from n then raise exception 'Le nombre de jours demandé (%) ne correspond pas aux dates : % jours ouvrés.', sirh.num(new.nb), sirh.num(n); end if;
  if new.type = 'CP' and (c->>'maxReq')::numeric > 0 and n > (c->>'maxReq')::numeric then
    raise exception 'Une demande ne peut pas dépasser % jours ouvrés.', c->>'maxReq'; end if;
  select * into ov from absences where emp = new.emp and statut in ('En attente','Validée') and debut <= new.fin and fin >= new.debut limit 1;
  if found then raise exception 'Vous avez déjà une demande sur cette période (du % au %).', sirh.fd(ov.debut), sirh.fd(ov.fin); end if;
  if new.type = 'TT' and p.dept in ('Production','Logistique') then raise exception 'Télétravail non autorisé : poste sur site (%).', p.dept; end if;
  r := case when new.type = 'RTT' then case p.csp when 'Cadre' then (c->>'rttCadre')::numeric when 'Agent de maîtrise' then (c->>'rttAM')::numeric else 0 end
            when new.type = 'EM' then (c->>'em')::numeric end;
  if new.type = 'RTT' and r = 0 then raise exception 'Pas de RTT pour la catégorie %.', lower(p.csp); end if;
  if new.type = 'CP' then
    dispo := p.cp - coalesce((select sum(nb) from absences where emp = new.emp and type = 'CP' and ((statut = 'Validée' and not past) or statut = 'En attente')), 0);
    if n > dispo + (c->>'advance')::numeric then raise exception 'Solde insuffisant : % j demandés pour % j disponibles.', sirh.num(n), sirh.num(dispo); end if;
  elsif r is not null then
    dispo := r - coalesce((select sum(nb) from absences where emp = new.emp and type = new.type and statut in ('Validée','En attente')
                                                             and extract(year from debut) = extract(year from new.debut)), 0);
    if n > dispo then raise exception 'Solde insuffisant : % j demandés pour % j disponibles.', sirh.num(n), sirh.num(dispo); end if;
  end if;
  if new.type = 'TT' then
    for wk in select date_trunc('week', g)::date m, count(*) k from generate_series(new.debut, new.fin, interval '1 day') g where sirh.is_wd(g::date, pent) group by 1 loop
      if wk.k + (select count(*) from absences a, generate_series(a.debut, a.fin, interval '1 day') g
                 where a.emp = new.emp and a.type = 'TT' and a.statut in ('Validée','En attente') and date_trunc('week', g)::date = wk.m and sirh.is_wd(g::date, pent))
         > (c->>'ttMax')::int then
        raise exception 'Télétravail limité à % jour(s) par semaine (semaine du %).', c->>'ttMax', sirh.fd(wk.m); end if;
    end loop;
  end if;
  return new;
end $$;
drop trigger if exists abs_check on sirh.absences;
create trigger abs_check before insert on sirh.absences for each row execute function sirh.check_abs();

-- garde-fou des modifications : seul le statut change (la colonne « past » est figée aussi)
create or replace function sirh.guard_abs() returns trigger language plpgsql as $$
begin
  if sirh.seeding() or sirh.admin_free() then return new; end if;
  if (new.emp, new.type, new.debut, new.fin, new.pm, new.am, new.nb, new.cree, new.comment, new.past) is distinct from
     (old.emp, old.type, old.debut, old.fin, old.pm, old.am, old.nb, old.cree, old.comment, old.past)
    then raise exception 'Seul le statut d''une demande peut être modifié.'; end if;
  if new.statut in ('Validée','Refusée') then new.par := sirh.me(); end if;
  if new.statut = 'Refusée' and coalesce(trim(new.motif),'') = '' then raise exception 'Le motif du refus est obligatoire.'; end if;
  if new.statut = 'Annulée' then new.par := old.par; new.motif := old.motif; end if;
  return new;
end $$;

-- heures supplémentaires
create or replace function sirh.check_hs() returns trigger language plpgsql security definer set search_path = sirh as $$
declare t date := sirh.today();
begin
  if sirh.seeding() or sirh.admin_free() then return new; end if;
  if (select csp from employees where id = new.emp) = 'Cadre' then raise exception 'Les cadres ne déclarent pas d''heures supplémentaires.'; end if;
  if new.date > t then raise exception 'Impossible de déclarer des heures pour une date future.'; end if;
  if new.date < t - 30 then raise exception 'Les heures se déclarent dans les 30 jours. Au-delà, contactez les RH.'; end if;
  if new.h < 0.5 or new.h > 8 or new.h * 2 <> round(new.h * 2) then raise exception 'Indiquez un nombre d''heures entre 0,5 et 8, par demi-heure.'; end if;
  if coalesce(trim(new.motif),'') = '' then raise exception 'Le motif est obligatoire.'; end if;
  new.motif := left(trim(new.motif), 120); new.par := ''; new.mot := ''; new.cree := t;
  return new;
end $$;
drop trigger if exists hs_check on sirh.heures_sup;
create trigger hs_check before insert on sirh.heures_sup for each row execute function sirh.check_hs();
create or replace function sirh.guard_hs() returns trigger language plpgsql as $$
begin
  if sirh.seeding() or sirh.admin_free() then return new; end if;
  if (new.emp, new.date, new.h, new.motif, new.cree) is distinct from (old.emp, old.date, old.h, old.motif, old.cree)
    then raise exception 'Seul le statut d''une déclaration peut être modifié.'; end if;
  new.par := sirh.me();
  if new.statut = 'Refusée' and coalesce(trim(new.mot),'') = '' then raise exception 'Le motif du refus est obligatoire.'; end if;
  return new;
end $$;

-- délégations : un manager délègue à son propre manager ou à un manager de même niveau, sans chevauchement
create or replace function sirh.check_del() returns trigger language plpgsql security definer set search_path = sirh as $$
begin
  if sirh.seeding() or sirh.admin_free() then return new; end if;
  if tg_op = 'UPDATE' then
    if (new.from_emp, new.to_emp, new.debut, new.fin, new.cree) is distinct from (old.from_emp, old.to_emp, old.debut, old.fin, old.cree) or (old.rev and not new.rev)
      then raise exception 'Une délégation ne peut qu''être révoquée.'; end if;
    return new;
  end if;
  if not exists(select 1 from employees where manager = new.from_emp) then raise exception 'Seul un manager peut déléguer ses validations.'; end if;
  if not (new.to_emp = sirh.mgr_of(new.from_emp)
          or (sirh.mgr_of(new.to_emp) = sirh.mgr_of(new.from_emp) and exists(select 1 from employees where manager = new.to_emp)))
    then raise exception 'La délégation se fait à votre manager ou à un manager de même niveau.'; end if;
  if new.debut < sirh.today() then raise exception 'Une délégation ne peut pas commencer dans le passé.'; end if;
  if exists(select 1 from delegations where from_emp = new.from_emp and not rev and debut <= new.fin and fin >= new.debut)
    then raise exception 'Une délégation existe déjà sur cette période.'; end if;
  new.rev := false; new.cree := sirh.today();
  return new;
end $$;
drop trigger if exists del_check on sirh.delegations;
create trigger del_check before insert or update on sirh.delegations for each row execute function sirh.check_del();

-- paramétrage : valeurs bornées comme à l'écran, chaque changement tracé
create or replace function sirh.check_settings() returns trigger language plpgsql security definer set search_path = sirh as $$
declare f record; o jsonb; nw jsonb; fmt text; ov text; nv text;
begin
  if sirh.seeding() then return new; end if;
  if new.k = 'roles' then perform sirh.check_roles(new.v, case when tg_op = 'UPDATE' then old.v end); return new; end if;  -- section 17
  if new.k = 'parcours' then  -- section 19 : écrit seulement par sirh.parc_referents
    if coalesce(current_setting('sirh.parc_ok', true), '') <> 'on' then raise exception 'Ce paramètre se modifie depuis l''écran Arrivées et départs.'; end if; return new; end if;
  if new.k <> 'cfg' then raise exception 'Paramètre inconnu.'; end if;
  if jsonb_typeof(new.v) <> 'object' or exists(select 1 from jsonb_object_keys(new.v) j where j not in (select k from sirh.cfg_fields()))
    then raise exception 'Règle de paramétrage inconnue.'; end if;
  for f in select * from sirh.cfg_fields() loop
    if new.v ? f.k then
      if f.mi is null then
        if jsonb_typeof(new.v->f.k) <> 'boolean' then raise exception '% : valeur oui / non attendue.', f.l; end if;
      elsif jsonb_typeof(new.v->f.k) <> 'number' or (new.v->>f.k)::numeric < f.mi or (new.v->>f.k)::numeric > f.ma then
        raise exception '% : saisissez une valeur entre % et %.', f.l, sirh.num(f.mi), sirh.num(f.ma);
      elsif mod((new.v->>f.k)::numeric, f.stp) <> 0 then
        raise exception '% : la valeur doit être un multiple de %.', f.l, sirh.num(f.stp);
      end if;
    end if;
  end loop;
  if tg_op = 'INSERT' and exists(select 1 from settings where k = new.k) then return new; end if;  -- upsert : tracé par la mise à jour
  o := sirh.def_cfg() || case when tg_op = 'UPDATE' then old.v else '{}'::jsonb end; nw := sirh.def_cfg() || new.v;
  for f in select * from sirh.cfg_fields() order by pos loop
    if o->f.k is distinct from nw->f.k then
      ov := case when f.k = 'start' then (array['janvier','février','mars','avril','mai','juin','juillet','août','septembre','octobre','novembre','décembre'])[(o->>f.k)::int + 1]
                 when f.mi is null then case when (o->>f.k)::boolean then 'oui' else 'non' end else sirh.num((o->>f.k)::numeric) end;
      nv := case when f.k = 'start' then (array['janvier','février','mars','avril','mai','juin','juillet','août','septembre','octobre','novembre','décembre'])[(nw->>f.k)::int + 1]
                 when f.mi is null then case when (nw->>f.k)::boolean then 'oui' else 'non' end else sirh.num((nw->>f.k)::numeric) end;
      perform sirh.audit('Paramétrage modifié', '', f.l || ' : ' || ov || ' → ' || nv);
    end if;
  end loop;
  return new;
end $$;
drop trigger if exists set_check on sirh.settings;
create trigger set_check before insert or update on sirh.settings for each row execute function sirh.check_settings();

-- ---------- 2. journal d'audit rempli par la base ----------
create or replace function sirh.log_abs() returns trigger language plpgsql security definer set search_path = sirh as $$
declare txt text := sirh.per_txt(new.type, new.debut, new.fin, new.nb);
begin
  if sirh.seeding() then return null; end if;
  if tg_op = 'INSERT' then
    perform sirh.audit(case when new.type = 'MAL' then 'Arrêt maladie saisi' else 'Demande créée' end, new.emp, txt);
  elsif new.statut is distinct from old.statut then
    perform sirh.audit(case new.statut when 'Validée' then 'Demande validée' when 'Refusée' then 'Demande refusée' when 'Annulée' then 'Demande annulée' else 'Demande modifiée' end,
      new.emp, txt || case when new.statut = 'Refusée' and coalesce(new.motif,'') <> '' then ' · motif : ' || new.motif else '' end
                   || case when new.statut in ('Validée','Refusée') then sirh.deleg_txt(new.emp) else '' end);
  end if;
  return null;
end $$;
drop trigger if exists abs_log on sirh.absences;
create trigger abs_log after insert or update on sirh.absences for each row execute function sirh.log_abs();

create or replace function sirh.log_hs() returns trigger language plpgsql security definer set search_path = sirh as $$
declare txt text := sirh.num(new.h) || ' h le ' || sirh.fd(new.date) || ' · ' || new.motif;
begin
  if sirh.seeding() then return null; end if;
  if tg_op = 'INSERT' then perform sirh.audit('Heures sup. déclarées', new.emp, txt);
  elsif new.statut is distinct from old.statut then
    perform sirh.audit(case when new.statut = 'Validée' then 'Heures sup. validées' else 'Heures sup. refusées' end, new.emp,
      txt || case when coalesce(new.mot,'') <> '' then ' · motif : ' || new.mot else '' end || sirh.deleg_txt(new.emp));
  end if;
  return null;
end $$;
drop trigger if exists hs_log on sirh.heures_sup;
create trigger hs_log after insert or update on sirh.heures_sup for each row execute function sirh.log_hs();

create or replace function sirh.log_del() returns trigger language plpgsql security definer set search_path = sirh as $$
begin
  if sirh.seeding() then return null; end if;
  if tg_op = 'INSERT' then perform sirh.audit('Délégation créée', new.to_emp, 'Validations déléguées du ' || sirh.fd(new.debut) || ' au ' || sirh.fd(new.fin));
  elsif new.rev and not old.rev then perform sirh.audit('Délégation révoquée', new.to_emp, 'Délégation du ' || sirh.fd(new.debut) || ' au ' || sirh.fd(new.fin));
  end if;
  return null;
end $$;
drop trigger if exists del_log on sirh.delegations;
create trigger del_log after insert or update on sirh.delegations for each row execute function sirh.log_del();

create or replace function sirh.log_doc() returns trigger language plpgsql security definer set search_path = sirh as $$
begin
  if sirh.seeding() then return null; end if;
  if tg_table_name = 'doc_requests' then
    if tg_op = 'INSERT' then perform sirh.audit('Document demandé', new.emp, new.t); end if;
  elsif new.rib then perform sirh.audit('Document déposé', new.emp, 'RIB (fichier ' || coalesce(new.file,'') || ')');
  elsif new.gen = 'att' then perform sirh.audit('Document ajouté', new.emp, new.t || ' (demande traitée)');
  else perform sirh.audit('Document ajouté', new.emp, case new.cat when 'contrat' then 'Contrat' when 'paie' then 'Paie' when 'carriere' then 'Carrière'
      when 'formation' then 'Formation' when 'sante' then 'Santé' when 'admin' then 'Administratif' else new.cat end || ' · ' || new.t);
  end if;
  return null;
end $$;
drop trigger if exists doc_log on sirh.documents;
create trigger doc_log after insert on sirh.documents for each row execute function sirh.log_doc();
drop trigger if exists dreq_log on sirh.doc_requests;
create trigger dreq_log after insert on sirh.doc_requests for each row execute function sirh.log_doc();

-- plus d'écriture directe dans le journal : seulement des événements de consultation, au nom de la personne connectée
drop policy if exists log_ins on sirh.audit_log;
revoke insert, update on sirh.audit_log from authenticated;
create or replace function sirh.log_event(act text, target text default '', detail text default '') returns void language plpgsql security definer set search_path = sirh as $$
begin
  if sirh.me() = '' then raise exception 'Connexion requise.'; end if;
  if act not in ('Export','Déconnexion','Consultation de fiche','Document téléchargé','Vue en tant que','Validation malgré une sous-couverture','Question à l''assistant RH','Coffre-fort ouvert') then raise exception 'Événement non autorisé.'; end if;
  if coalesce(target,'') <> '' and not exists(select 1 from employees where id = target) then raise exception 'Salarié inconnu.'; end if;
  if act = 'Vue en tant que' and not sirh.has_role('admin') then raise exception 'Événement non autorisé.'; end if;
  if act in ('Consultation de fiche','Document téléchargé','Validation malgré une sous-couverture') and not sirh.can_see(target) then raise exception 'Hors de votre périmètre.'; end if;
  if (select count(*) from audit_log where actor = sirh.me() and ts >= to_char(now() at time zone 'Europe/Paris' - interval '1 minute','YYYY-MM-DD"T"HH24:MI')) > 60
    then raise exception 'Trop d''événements.'; end if;
  perform sirh.audit(act, target, left(coalesce(detail,''), 200));
end $$;
revoke all on function sirh.log_event(text,text,text) from public, anon;
grant execute on function sirh.log_event(text,text,text) to authenticated;
drop function if exists sirh.log_failed_login(text);

-- la remise à zéro ne déclenche ni contrôles ni journal
-- habilitations, visites médicales et entretiens professionnels (section 8 pour les règles ; tables créées ici car reset_from_seed les utilise)
create table if not exists sirh.habilitations(id bigserial primary key, emp text not null references sirh.employees(id), kind text not null check (kind in ('caces','elec','sst','vm')),
  label text not null, obtenu date not null, expire date not null, planned date, par text default '', cree date not null default sirh.today(), check (expire > obtenu));
create table if not exists sirh.entretiens(id bigserial primary key, emp text not null references sirh.employees(id), kind text not null check (kind in ('EP','BILAN')),
  date date, planned date, par text default '', cree date not null default sirh.today(), check (date is not null or planned is not null));
create or replace function sirh.reset_from_seed() returns text language plpgsql security definer set search_path = sirh as $$
declare s jsonb;
begin
  if not (sirh.has_role('admin') or coalesce(auth.jwt()->>'role','') = 'service_role') then raise exception 'Réservé à l''administratrice'; end if;
  select v into s from seed where k = 'demo'; if s is null then raise exception 'Aucun jeu de démo'; end if;
  perform set_config('sirh.seeding', 'on', true);
  truncate absences, heures_sup, delegations, documents, doc_requests, audit_log restart identity;
  delete from settings where true;
  delete from sirh_auth.attempts where true;
  delete from prefs where true;
  delete from ctrl_anom where true;
  delete from habilitations where true; delete from entretiens where true;
  insert into habilitations select * from jsonb_populate_recordset(null::habilitations, coalesce(s->'habilitations','[]'));
  insert into entretiens select * from jsonb_populate_recordset(null::entretiens, coalesce(s->'entretiens','[]'));
  perform setval(pg_get_serial_sequence('sirh.habilitations','id'), greatest(1,(select coalesce(max(id),0) from habilitations)));
  perform setval(pg_get_serial_sequence('sirh.entretiens','id'), greatest(1,(select coalesce(max(id),0) from entretiens)));
  insert into absences select * from jsonb_populate_recordset(null::absences, s->'absences');
  insert into heures_sup select * from jsonb_populate_recordset(null::heures_sup, s->'heures_sup');
  insert into delegations select * from jsonb_populate_recordset(null::delegations, s->'delegations');
  insert into doc_requests select * from jsonb_populate_recordset(null::doc_requests, s->'doc_requests');
  insert into audit_log(ts, actor, act, target, detail) select ts, actor, act, target, detail from jsonb_populate_recordset(null::audit_log, s->'audit_log');
  perform setval(pg_get_serial_sequence('sirh.absences','id'), greatest(1,(select coalesce(max(id),0) from absences)));
  perform setval(pg_get_serial_sequence('sirh.heures_sup','id'), greatest(1,(select coalesce(max(id),0) from heures_sup)));
  perform setval(pg_get_serial_sequence('sirh.delegations','id'), greatest(1,(select coalesce(max(id),0) from delegations)));
  perform setval(pg_get_serial_sequence('sirh.doc_requests','id'), greatest(1,(select coalesce(max(id),0) from doc_requests)));
  if to_regclass('sirh.postes') is not null then perform sirh.recrut_seed(); end if;
  if to_regclass('sirh.ts_demandes') is not null then perform sirh.ts_seed(); end if;
  if to_regclass('sirh.notifs') is not null then perform sirh.notifs_seed(); end if;
  if to_regclass('sirh.humeur') is not null then perform sirh.humeur_seed(); end if;
  perform sirh.audit_purge();  -- journal d'audit conservé 1 an glissant (section 17)
  if to_regclass('sirh.centres_couts') is not null then perform sirh.cc_seed(); end if;  -- section 18
  if to_regclass('sirh.parcours') is not null then perform sirh.parc_seed(); end if;  -- section 19
  if to_regclass('sirh.fo_demandes') is not null then perform sirh.fo_seed(); end if;  -- section 20
  if to_regclass('sirh.tal_evals') is not null then perform sirh.tal_seed(); end if;  -- section 21
  perform set_config('sirh.seeding', '', true);
  return 'ok ' || (select ts from seed where k = 'demo');
end $$;

-- ---------- 3. blocage de connexion (crochet « password verification attempt » du serveur d'authentification) ----------
create schema if not exists sirh_auth;  -- non exposé par l'API
create table if not exists sirh_auth.attempts(user_id uuid primary key, fails int not null default 0, last_fail timestamptz, locked_until timestamptz);
create or replace function sirh_auth.password_attempt(event jsonb) returns jsonb language plpgsql security definer set search_path = sirh, sirh_auth as $$
declare uid uuid := (event->>'user_id')::uuid; ok boolean := (event->>'valid')::boolean; a sirh_auth.attempts; mail text; emp text; wait int;
begin
  select email, raw_app_meta_data->>'emp' into mail, emp from auth.users where id = uid;
  select * into a from sirh_auth.attempts where user_id = uid;
  if a.locked_until > now() then
    wait := ceil(extract(epoch from a.locked_until - now()));
    return jsonb_build_object('decision','reject','message','Trop de tentatives. Réessayez dans ' || wait || ' secondes.','should_logout_user',false);
  end if;
  if ok then
    delete from sirh_auth.attempts where user_id = uid;
    insert into sirh.audit_log(ts, actor, act, target, detail) values (sirh.stamp(), coalesce(emp,''), 'Connexion', coalesce(emp,''), '');
    return jsonb_build_object('decision','continue');
  end if;
  insert into sirh_auth.attempts(user_id, fails, last_fail) values (uid, 1, now())
    on conflict (user_id) do update set fails = case when sirh_auth.attempts.last_fail < now() - interval '15 minutes' then 1 else sirh_auth.attempts.fails + 1 end, last_fail = now()
    returning * into a;
  insert into sirh.audit_log(ts, actor, act, target, detail) values (sirh.stamp(), '', 'Échec de connexion', coalesce(emp,''), left(coalesce(mail,''), 80));
  if a.fails >= 5 then
    update sirh_auth.attempts set fails = 0, locked_until = now() + interval '60 seconds' where user_id = uid;
    insert into sirh.audit_log(ts, actor, act, target, detail) values (sirh.stamp(), '', 'Compte bloqué', coalesce(emp,''), left(coalesce(mail,''), 80) || ' · 5 échecs, blocage de 60 secondes');
    return jsonb_build_object('decision','reject','message','Trop de tentatives. Réessayez dans 60 secondes.','should_logout_user',false);
  end if;
  return jsonb_build_object('decision','continue');
end $$;
grant usage on schema sirh_auth to supabase_auth_admin;
grant execute on function sirh_auth.password_attempt(jsonb) to supabase_auth_admin;
revoke all on function sirh_auth.password_attempt(jsonb) from public, anon, authenticated;
revoke all on sirh_auth.attempts from public, anon, authenticated;

-- ---------- 4. « aujourd'hui » à l'heure de Paris partout, y compris dans les règles d'accès ----------
create or replace function sirh.delegators() returns setof text language sql stable security definer set search_path = sirh as $$
  select from_emp from delegations where to_emp = sirh.me() and not rev and debut <= sirh.today() and fin >= sirh.today() $$;
drop policy if exists hs_ins on sirh.heures_sup;
create policy hs_ins on sirh.heures_sup for insert to authenticated with check ((emp = sirh.me() and statut = 'En attente' and date <= sirh.today()) or sirh.has_role('admin'));

-- ---------- 5. tableau de bord personnalisable : préférences individuelles ----------
create table if not exists sirh.prefs(emp text primary key, v jsonb not null, updated timestamptz not null default now());
alter table sirh.prefs enable row level security;
drop policy if exists prefs_own on sirh.prefs;
create policy prefs_own on sirh.prefs for all to authenticated using (emp = sirh.me()) with check (emp = sirh.me());
grant select, insert, update, delete on sirh.prefs to authenticated;
grant all on sirh.prefs to service_role;
-- forme attendue : {"w":[{"id":"cp","s":"S"},…], "sc":["conges",…]} ; seuls des identifiants, jamais de données
create or replace function sirh.check_prefs() returns trigger language plpgsql as $$
begin
  if octet_length(new.v::text) > 4000 or jsonb_typeof(new.v) <> 'object'
     or exists(select 1 from jsonb_object_keys(new.v) k where k not in ('w','sc'))
     or jsonb_typeof(coalesce(new.v->'w','[]')) <> 'array' or jsonb_typeof(coalesce(new.v->'sc','[]')) <> 'array'
     or jsonb_array_length(coalesce(new.v->'w','[]')) > 30 or jsonb_array_length(coalesce(new.v->'sc','[]')) > 20
     or exists(select 1 from jsonb_array_elements(coalesce(new.v->'w','[]')) x
               where jsonb_typeof(x) <> 'object' or coalesce(x->>'s','') not in ('S','M','L')
                  or coalesce(x->>'id','') not in ('cp','rtt','em','hs','next','todo','mates','teamabs','manager','mydemandes','mydocs','alertes','rhpend','effectif','adm-kpi','adm-viewas','adm-checks','since','teamcov','myexp','humeur','veille'))
     or exists(select 1 from jsonb_array_elements(coalesce(new.v->'sc','[]')) x where jsonb_typeof(x) <> 'string'
                  or (x#>>'{}') not in ('conges','heures','bulletin','mesdocs','planning','annuaire','equipe','gta','demandes','pilotage','parametrage','docs','journal','controles','recettes','veille'))
     or (select count(*) <> count(distinct x->>'id') from jsonb_array_elements(coalesce(new.v->'w','[]')) x)
     or (select count(*) <> count(distinct x) from jsonb_array_elements(coalesce(new.v->'sc','[]')) x)
  then raise exception 'Préférences de tableau de bord invalides.'; end if;
  new.updated := now();
  return new;
end $$;
drop trigger if exists prefs_check on sirh.prefs;
create trigger prefs_check before insert or update on sirh.prefs for each row execute function sirh.check_prefs();

-- ---------- 6. réserves des lots précédents ----------
-- paramétrage : jamais en « voir en tant que »
drop policy if exists set_write on sirh.settings;
create policy set_write on sirh.settings for all to authenticated using (sirh.is_staff() and sirh.view_as() is null) with check (sirh.is_staff() and sirh.view_as() is null);
-- dates de création à l'heure de Paris
alter table sirh.absences alter column cree set default sirh.today();
alter table sirh.heures_sup alter column cree set default sirh.today();
alter table sirh.delegations alter column cree set default sirh.today();
alter table sirh.doc_requests alter column cree set default sirh.today();

-- ---------- 7. centre de contrôle RH : historique des anomalies (administratrice uniquement) ----------
create table if not exists sirh.ctrl_anom(k text primary key, chk text not null, cat text not null, sev text not null, emp text, label text not null,
  first_seen timestamptz not null default now(), resolved_at timestamptz);
alter table sirh.ctrl_anom add column if not exists origin date;
alter table sirh.ctrl_anom enable row level security;
drop policy if exists ctrl_admin on sirh.ctrl_anom;
create policy ctrl_admin on sirh.ctrl_anom for select to authenticated using (sirh.admin_free());
revoke insert, update, delete on sirh.ctrl_anom from authenticated;
grant select on sirh.ctrl_anom to service_role;
-- l'écran envoie les anomalies détectées ; la base note les nouvelles et marque « résolues » celles qui ont disparu
create or replace function sirh.ctrl_sync(cur jsonb) returns jsonb language plpgsql security definer set search_path = sirh as $$
declare res jsonb;
begin
  if not sirh.admin_free() then raise exception 'Réservé à l''administratrice.'; end if;
  if jsonb_typeof(cur) <> 'array' or jsonb_array_length(cur) > 5000 then raise exception 'Liste d''anomalies invalide.'; end if;
  if exists(select 1 from jsonb_array_elements(cur) x where jsonb_typeof(x) <> 'object' or coalesce(x->>'k','') = '' or coalesce(x->>'chk','') = ''
              or coalesce(x->>'sev','') not in ('crit','verif') or (x->>'origin' is not null and x->>'origin' !~ '^\d{4}-\d{2}-\d{2}$')) then
    raise exception 'Liste d''anomalies invalide.'; end if;
  insert into ctrl_anom(k, chk, cat, sev, emp, label, origin)
    select distinct on (x->>'k') left(x->>'k',200), left(x->>'chk',20), left(x->>'cat',40), x->>'sev', left(x->>'emp',20), left(x->>'label',300), (x->>'origin')::date
    from jsonb_array_elements(cur) x
  on conflict (k) do update set label = excluded.label, sev = excluded.sev, origin = excluded.origin,
    first_seen = case when ctrl_anom.resolved_at is not null then now() else ctrl_anom.first_seen end, resolved_at = null;
  update ctrl_anom a set resolved_at = now() where a.resolved_at is null and not exists(select 1 from jsonb_array_elements(cur) x where x->>'k' = a.k);
  select jsonb_build_object(
    'open', coalesce((select jsonb_object_agg(k, first_seen) from ctrl_anom where resolved_at is null), '{}'::jsonb),
    'resolved', coalesce((select jsonb_agg(r order by r.resolved_at desc) from (select chk, cat, sev, emp, label, origin, first_seen, resolved_at from ctrl_anom
                 where resolved_at is not null and resolved_at > now() - interval '30 days' order by resolved_at desc limit 100) r), '[]'::jsonb)) into res;
  return res;
end $$;
revoke all on function sirh.ctrl_sync(jsonb) from public, anon;
grant execute on function sirh.ctrl_sync(jsonb) to authenticated;

-- ---------- 8. habilitations, visites et entretiens : lecture selon le périmètre, écriture RH / administratrice ----------
alter table sirh.habilitations enable row level security; alter table sirh.entretiens enable row level security;
drop policy if exists hab_read on sirh.habilitations; drop policy if exists hab_write on sirh.habilitations;
drop policy if exists ent_read on sirh.entretiens; drop policy if exists ent_write on sirh.entretiens;
-- le manager voit les habilitations de son équipe, pas les visites médicales (santé)
create policy hab_read on sirh.habilitations for select to authenticated using (sirh.is_staff() or emp = sirh.me() or (kind <> 'vm' and sirh.can_see(emp)));
create policy hab_write on sirh.habilitations for all to authenticated using (sirh.is_staff() and sirh.view_as() is null) with check (sirh.is_staff() and sirh.view_as() is null);
create policy ent_read on sirh.entretiens for select to authenticated using (sirh.can_see(emp));
create policy ent_write on sirh.entretiens for all to authenticated using (sirh.is_staff() and sirh.view_as() is null) with check (sirh.is_staff() and sirh.view_as() is null);
grant select, insert, update on sirh.habilitations, sirh.entretiens to authenticated;
grant usage on sequence sirh.habilitations_id_seq, sirh.entretiens_id_seq to authenticated;
grant select on sirh.habilitations, sirh.entretiens to service_role;
create or replace function sirh.check_hab() returns trigger language plpgsql as $$
begin
  if new.planned is not null and not sirh.is_wd(new.planned, coalesce((sirh.cfg()->>'pentecote')::boolean, false)) and (tg_op = 'INSERT' or new.planned is distinct from old.planned) then raise exception 'Choisissez un jour ouvré pour la date prévue (ni week-end ni jour férié).'; end if;
  if sirh.seeding() then return new; end if;
  if tg_op = 'UPDATE' and (new.emp, new.kind, new.label, new.obtenu, new.expire) is distinct from (old.emp, old.kind, old.label, old.obtenu, old.expire)
    then raise exception 'Une habilitation enregistrée ne se modifie pas : enregistrez un renouvellement.'; end if;
  if new.obtenu > sirh.today() then raise exception 'La date d''obtention ne peut pas être dans le futur.'; end if;
  if new.planned is not null and new.planned < sirh.today() and (tg_op = 'INSERT' or new.planned is distinct from old.planned)
    then raise exception 'La date planifiée ne peut pas être dans le passé.'; end if;
  if new.expire > new.obtenu + make_interval(years => case new.kind when 'caces' then 5 when 'elec' then 3 when 'sst' then 2 else 5 end) + interval '31 days'
    then raise exception 'Durée de validité trop longue pour ce titre.'; end if;
  new.par := sirh.me(); return new;
end $$;
drop trigger if exists hab_check on sirh.habilitations;
create trigger hab_check before insert or update on sirh.habilitations for each row execute function sirh.check_hab();
create or replace function sirh.check_ent() returns trigger language plpgsql as $$
begin
  if new.planned is not null and not sirh.is_wd(new.planned, coalesce((sirh.cfg()->>'pentecote')::boolean, false)) and (tg_op = 'INSERT' or new.planned is distinct from old.planned) then raise exception 'Choisissez un jour ouvré pour la date prévue (ni week-end ni jour férié).'; end if;
  if sirh.seeding() then return new; end if;
  if new.date is not null and new.date > sirh.today() then raise exception 'Un entretien réalisé ne peut pas être daté dans le futur.'; end if;
  if new.planned is not null and new.planned < sirh.today() and (tg_op = 'INSERT' or new.planned is distinct from old.planned)
    then raise exception 'La date planifiée ne peut pas être dans le passé.'; end if;
  if tg_op = 'UPDATE' and old.date is not null and new.date is distinct from old.date then raise exception 'Un entretien réalisé ne se modifie pas.'; end if;
  if tg_op = 'UPDATE' and (new.emp, new.kind) is distinct from (old.emp, old.kind) then raise exception 'Le salarié et le type d''un entretien ne se modifient pas.'; end if;
  new.par := sirh.me(); return new;
end $$;
drop trigger if exists ent_check on sirh.entretiens;
create trigger ent_check before insert or update on sirh.entretiens for each row execute function sirh.check_ent();
create or replace function sirh.log_hab() returns trigger language plpgsql security definer set search_path = sirh as $$
begin
  if sirh.seeding() then return null; end if;
  if tg_table_name = 'habilitations' then
    if tg_op = 'INSERT' then perform sirh.audit('Habilitation renouvelée', new.emp, new.label || ' · valable jusqu''au ' || sirh.fd(new.expire));
    elsif new.planned is distinct from old.planned then perform sirh.audit('Renouvellement planifié', new.emp, new.label || coalesce(' · le ' || sirh.fd(new.planned), ' · planification retirée')); end if;
  else
    if new.date is not null and (tg_op = 'INSERT' or old.date is null) then
      perform sirh.audit('Entretien enregistré', new.emp, case new.kind when 'EP' then 'Entretien professionnel' else 'Bilan à 6 ans' end || ' du ' || sirh.fd(new.date));
    elsif new.planned is not null then
      perform sirh.audit('Entretien planifié', new.emp, case new.kind when 'EP' then 'Entretien professionnel' else 'Bilan à 6 ans' end || ' le ' || sirh.fd(new.planned)); end if;
  end if;
  return null;
end $$;
drop trigger if exists hab_log on sirh.habilitations; drop trigger if exists ent_log on sirh.entretiens;
create trigger hab_log after insert or update on sirh.habilitations for each row execute function sirh.log_hab();
create trigger ent_log after insert or update on sirh.entretiens for each row execute function sirh.log_hab();

-- ---------- 9. veille RH : alertes rédigées par l'agent IA de veille (agent Claude Code « veille-rh ») ----------
-- L'agent lit la base, analyse, puis publie tout en une fois par sirh.veille_publish (clé de service uniquement).
-- Destinataires : le service RH (pour = 'rh') ou un manager (pour = 'manager', mgr = son id).
-- Un manager ne reçoit que des alertes sur sa propre équipe, et jamais d'information de santé.
create table if not exists sirh.veille_runs(id bigserial primary key, ts timestamptz not null default now(), jour date not null,
  modele text not null default '', stats jsonb not null default '{}'::jsonb);
create table if not exists sirh.veille_notes(id bigserial primary key, run bigint not null references sirh.veille_runs(id) on delete cascade,
  mgr text references sirh.employees(id), texte text not null);
create table if not exists sirh.veille(id bigserial primary key, run bigint not null references sirh.veille_runs(id) on delete cascade,
  pour text not null check (pour in ('rh','manager')), mgr text references sirh.employees(id), prio smallint not null check (prio between 1 and 3),
  cat text not null check (cat in ('conformite','securite','sante','absences','temps','soldes')), emp text references sirh.employees(id),
  titre text not null, pourquoi text not null, action text not null, echeance date, faits text[] not null default '{}',
  check ((pour = 'rh' and mgr is null) or (pour = 'manager' and mgr is not null)), check (not (pour = 'manager' and cat = 'sante')));
create index if not exists veille_run_idx on sirh.veille(run); create index if not exists veille_mgr_idx on sirh.veille(mgr);
alter table sirh.veille_runs enable row level security; alter table sirh.veille_notes enable row level security; alter table sirh.veille enable row level security;
drop policy if exists vr_read on sirh.veille_runs; drop policy if exists vn_read on sirh.veille_notes; drop policy if exists v_read on sirh.veille;
-- date et heure des passages : sans contenu, lisibles par toute personne connectée
create policy vr_read on sirh.veille_runs for select to authenticated using (true);
-- RH et administratrice : tout ; manager : ce qui lui est adressé, ou adressé au manager qui lui a délégué ses validations
create policy vn_read on sirh.veille_notes for select to authenticated using (sirh.is_staff() or (mgr is not null and (mgr = sirh.me() or mgr in (select sirh.delegators()))));
create policy v_read on sirh.veille for select to authenticated using (sirh.is_staff() or (pour = 'manager' and (mgr = sirh.me() or mgr in (select sirh.delegators()))));
revoke all on sirh.veille_runs, sirh.veille_notes, sirh.veille from anon, authenticated;
grant select on sirh.veille_runs, sirh.veille_notes, sirh.veille to authenticated;
grant all on sirh.veille_runs, sirh.veille_notes, sirh.veille to service_role;
grant usage, select on all sequences in schema sirh to service_role;

-- publication d'un passage de veille : tout est vérifié, tout ou rien ; on garde les 14 derniers passages
create or replace function sirh.veille_publish(payload jsonb) returns jsonb language plpgsql security definer set search_path = sirh as $$
declare r bigint; x jsonb; m text; e text; n int := 0; nn int := 0; txt text;
begin
  if coalesce(auth.jwt()->>'role','') <> 'service_role' then raise exception 'Clé de service requise.'; end if;
  if jsonb_typeof(payload->'alertes') <> 'array' or jsonb_typeof(coalesce(payload->'notes','[]')) <> 'array'
     or jsonb_array_length(payload->'alertes') > 1500 or jsonb_array_length(coalesce(payload->'notes','[]')) > 400 then raise exception 'Veille invalide.'; end if;
  insert into veille_runs(jour, modele, stats) values (sirh.today(), left(coalesce(payload->>'modele',''), 60),
    case when jsonb_typeof(payload->'stats') = 'object' then payload->'stats' else '{}'::jsonb end) returning id into r;
  for x in select * from jsonb_array_elements(coalesce(payload->'notes','[]')) loop
    m := nullif(x->>'mgr', '');
    if m is not null and not exists(select 1 from employees where manager = m) then raise exception 'Note adressée à % qui n''est pas manager.', m; end if;
    if coalesce(x->>'texte','') = '' or length(x->>'texte') > 3000 then raise exception 'Note vide ou trop longue.'; end if;
    if m is not null and (x->>'texte') ~* '(maladie|malade|visite m[ée]dicale|m[ée]decin|arr[êe]t de travail)' then raise exception 'Note au manager % : information de santé interdite.', m; end if;
    insert into veille_notes(run, mgr, texte) values (r, m, x->>'texte'); nn := nn + 1;
  end loop;
  for x in select * from jsonb_array_elements(payload->'alertes') loop
    m := nullif(x->>'mgr', ''); e := nullif(x->>'emp', '');
    txt := coalesce(x->>'titre','') || ' ' || coalesce(x->>'pourquoi','') || ' ' || coalesce(x->>'action','');
    if coalesce(x->>'titre','') = '' or coalesce(x->>'pourquoi','') = '' or coalesce(x->>'action','') = ''
       or length(x->>'titre') > 160 or length(x->>'pourquoi') > 700 or length(x->>'action') > 300 then raise exception 'Alerte incomplète ou trop longue : %', left(x->>'titre', 80); end if;
    if e is not null and not exists(select 1 from employees where id = e) then raise exception 'Salarié inconnu : %', e; end if;
    if x->>'pour' = 'manager' then
      if m is null or not exists(select 1 from employees where manager = m) then raise exception 'Alerte adressée à % qui n''est pas manager.', m; end if;
      if e is not null and e <> m and sirh.mgr_of(e) <> m then raise exception 'Alerte au manager % sur % qui n''est pas dans son équipe.', m, e; end if;
      if txt ~* '(maladie|malade|visite m[ée]dicale|m[ée]decin|arr[êe]t de travail)' then raise exception 'Alerte au manager % : information de santé interdite.', m; end if;
    end if;
    insert into veille(run, pour, mgr, prio, cat, emp, titre, pourquoi, action, echeance, faits)
      values (r, x->>'pour', case when x->>'pour' = 'manager' then m end, (x->>'prio')::smallint, x->>'cat', e, x->>'titre', x->>'pourquoi', x->>'action',
              nullif(x->>'echeance','')::date, coalesce((select array_agg(left(f, 20)) from jsonb_array_elements_text(coalesce(x->'faits','[]')) f), '{}'));
    n := n + 1;
  end loop;
  delete from veille_runs where id not in (select id from veille_runs order by id desc limit 14);
  return jsonb_build_object('run', r, 'alertes', n, 'notes', nn);
end $$;
revoke all on function sirh.veille_publish(jsonb) from public, anon, authenticated;
grant execute on function sirh.veille_publish(jsonb) to service_role;

-- ---------- 10. notifications personnelles (« Mon espace ») ----------
-- Remplies uniquement par la base (déclencheurs) ; chacun ne lit que les siennes et ne peut modifier que « lu ».
create table if not exists sirh.notifs(id bigserial primary key, emp text not null references sirh.employees(id) on delete cascade,
  ts timestamptz not null default now(), k text not null check (k in ('ok','ko','info','att')), cat text not null check (cat in ('demande','heures','document','delegation','echeance','validation')),
  t text not null, go text not null default '', lu boolean not null default false);
create index if not exists notifs_emp on sirh.notifs(emp, ts desc);
alter table sirh.notifs enable row level security;
drop policy if exists notifs_read on sirh.notifs; drop policy if exists notifs_lu on sirh.notifs;
create policy notifs_read on sirh.notifs for select to authenticated using (emp = sirh.me() or (sirh.view_as() is not null and emp = sirh.view_as()));
create policy notifs_lu on sirh.notifs for update to authenticated using (emp = sirh.me() and sirh.view_as() is null) with check (emp = sirh.me() and sirh.view_as() is null);
revoke all on sirh.notifs from anon, authenticated;
grant select on sirh.notifs to authenticated; grant update (lu) on sirh.notifs to authenticated;
grant all on sirh.notifs to service_role; grant usage on sequence sirh.notifs_id_seq to service_role;

-- auteur lisible d'une action (la personne incarnée en « voir en tant que », sinon la personne connectée)
create or replace function sirh.actor_txt() returns text language sql stable security definer set search_path = sirh as $$
  select coalesce(sirh.full_name(coalesce(sirh.view_as(), sirh.me())), 'le service RH') $$;
create or replace function sirh.notify(e text, k text, cat text, t text, go text) returns void language sql security definer set search_path = sirh as $$
  insert into notifs(emp, k, cat, t, go) select e, k, cat, t, coalesce(go,'') where e is not null and exists(select 1 from employees where id = e) $$;
-- personnes qui valident pour e : son manager et ses délégués du moment
create or replace function sirh.deciders(e text) returns setof text language sql stable security definer set search_path = sirh as $$
  select m from (select sirh.mgr_of(e) m) x where m is not null
  union select to_emp from delegations where from_emp = sirh.mgr_of(e) and not rev and debut <= sirh.today() and fin >= sirh.today() $$;
revoke all on function sirh.notify(text,text,text,text,text) from public, anon, authenticated;

create or replace function sirh.notif_abs() returns trigger language plpgsql security definer set search_path = sirh as $$
declare who text := coalesce(sirh.view_as(), sirh.me()); per text := sirh.per_txt(new.type, new.debut, new.fin, new.nb); lbl text; d text;
begin
  if sirh.seeding() then return null; end if;
  lbl := case new.type when 'CP' then 'Congés payés' when 'RTT' then 'RTT' when 'TT' then 'Télétravail' when 'EM' then 'Enfant malade' when 'FOR' then 'Formation' else 'Absence' end;
  if tg_op = 'INSERT' then
    if new.statut = 'En attente' then
      for d in select * from sirh.deciders(new.emp) loop
        if d <> new.emp then perform sirh.notify(d, 'att', 'validation', 'Nouvelle demande de ' || sirh.full_name(new.emp) || ' à valider : ' ||
          case when new.type in ('EM','MAL') then 'absence' else lower(lbl) end || ' ' || case when new.debut = new.fin then 'le ' || sirh.fd(new.debut) else 'du ' || sirh.fd(new.debut) || ' au ' || sirh.fd(new.fin) end || '.', '#conges'); end if;
      end loop;
    elsif who <> new.emp and new.type <> 'MAL' then
      perform sirh.notify(new.emp, 'info', 'demande', 'Une absence a été enregistrée pour vous par ' || sirh.actor_txt() || ' : ' || per || '.', '#conges');
    end if;
  elsif new.statut is distinct from old.statut then
    if new.statut in ('Validée','Refusée') and who <> new.emp then
      perform sirh.notify(new.emp, case when new.statut = 'Validée' then 'ok' else 'ko' end, 'demande',
        'Votre demande « ' || lbl || ' » ' || case when new.debut = new.fin then 'du ' || sirh.fd(new.debut) else 'du ' || sirh.fd(new.debut) || ' au ' || sirh.fd(new.fin) end ||
        ' a été ' || case when new.statut = 'Validée' then 'validée' else 'refusée' end || ' par ' || sirh.actor_txt() ||
        case when new.statut = 'Refusée' and coalesce(new.motif,'') <> '' then ' · motif : ' || new.motif else '' end || '.', '#conges');
    elsif new.statut = 'Annulée' and old.statut in ('En attente','Validée') and who = new.emp then
      for d in select * from sirh.deciders(new.emp) loop
        if d <> new.emp then perform sirh.notify(d, 'info', 'validation', sirh.full_name(new.emp) || ' a annulé sa demande ' ||
          case when new.debut = new.fin then 'du ' || sirh.fd(new.debut) else 'du ' || sirh.fd(new.debut) || ' au ' || sirh.fd(new.fin) end || '.', '#conges'); end if;
      end loop;
    end if;
  end if;
  return null;
end $$;
drop trigger if exists abs_notif on sirh.absences;
create trigger abs_notif after insert or update on sirh.absences for each row execute function sirh.notif_abs();

create or replace function sirh.notif_hs() returns trigger language plpgsql security definer set search_path = sirh as $$
declare who text := coalesce(sirh.view_as(), sirh.me()); d text;
begin
  if sirh.seeding() then return null; end if;
  if tg_op = 'INSERT' and new.statut = 'En attente' then
    for d in select * from sirh.deciders(new.emp) loop
      if d <> new.emp then perform sirh.notify(d, 'att', 'validation', sirh.full_name(new.emp) || ' a déclaré ' || sirh.num(new.h) || ' h supplémentaires le ' || sirh.fd(new.date) || ' : à valider.', '#heures'); end if;
    end loop;
  elsif tg_op = 'UPDATE' and new.statut is distinct from old.statut and new.statut in ('Validée','Refusée') and who <> new.emp then
    perform sirh.notify(new.emp, case when new.statut = 'Validée' then 'ok' else 'ko' end, 'heures',
      'Vos heures supplémentaires du ' || sirh.fd(new.date) || ' (' || sirh.num(new.h) || ' h) ont été ' || case when new.statut = 'Validée' then 'validées' else 'refusées' end ||
      ' par ' || sirh.actor_txt() || case when new.statut = 'Refusée' and coalesce(new.mot,'') <> '' then ' · motif : ' || new.mot else '' end || '.', '#heures');
  end if;
  return null;
end $$;
drop trigger if exists hs_notif on sirh.heures_sup;
create trigger hs_notif after insert or update on sirh.heures_sup for each row execute function sirh.notif_hs();

create or replace function sirh.notif_del() returns trigger language plpgsql security definer set search_path = sirh as $$
begin
  if sirh.seeding() then return null; end if;
  if tg_op = 'INSERT' then
    perform sirh.notify(new.to_emp, 'info', 'delegation', sirh.full_name(new.from_emp) || ' vous a délégué ses validations du ' || sirh.fd(new.debut) || ' au ' || sirh.fd(new.fin) || '.', '#conges');
  elsif new.rev and not old.rev then
    perform sirh.notify(new.to_emp, 'info', 'delegation', 'La délégation de ' || sirh.full_name(new.from_emp) || ' (du ' || sirh.fd(new.debut) || ' au ' || sirh.fd(new.fin) || ') a été révoquée.', '#conges');
  end if;
  return null;
end $$;
drop trigger if exists del_notif on sirh.delegations;
create trigger del_notif after insert or update on sirh.delegations for each row execute function sirh.notif_del();

create or replace function sirh.notif_doc() returns trigger language plpgsql security definer set search_path = sirh as $$
begin
  if sirh.seeding() then return null; end if;
  if coalesce(new.by_emp,'') = new.emp or new.rib then return null; end if;
  perform sirh.notify(new.emp, 'info', 'document', case when new.gen = 'att' then 'Votre document est prêt : ' else 'Nouveau document dans votre dossier : ' end || new.t || '.', '#profil');
  return null;
end $$;
drop trigger if exists doc_notif on sirh.documents;
create trigger doc_notif after insert on sirh.documents for each row execute function sirh.notif_doc();

-- rendez-vous et renouvellements (visite médicale, habilitations, entretiens) : prévenir la personne concernée
create or replace function sirh.notif_hab() returns trigger language plpgsql security definer set search_path = sirh as $$
declare lbl text;
begin
  if sirh.seeding() then return null; end if;
  lbl := case when tg_table_name = 'entretiens' then case new.kind when 'EP' then 'entretien professionnel' else 'bilan à 6 ans' end
              when new.kind = 'vm' then 'visite médicale' else to_jsonb(new)->>'label' end;
  if tg_table_name = 'habilitations' and tg_op = 'INSERT' then
    if new.kind = 'vm' then perform sirh.notify(new.emp, 'ok', 'echeance', 'Votre visite médicale a été enregistrée. Prochaine visite avant le ' || sirh.fd(new.expire) || '.', '#espace');
    else perform sirh.notify(new.emp, 'ok', 'echeance', 'Votre habilitation « ' || lbl || ' » a été renouvelée, valable jusqu''au ' || sirh.fd(new.expire) || '.', '#espace'); end if;
  else
    if tg_table_name = 'entretiens' then
      if (to_jsonb(new)->>'date') is not null and (tg_op = 'INSERT' or (to_jsonb(old)->>'date') is null) then
        perform sirh.notify(new.emp, 'ok', 'echeance', 'Votre ' || lbl || ' du ' || sirh.fd((to_jsonb(new)->>'date')::date) || ' a été enregistré.', '#espace');
        return null;
      end if;
    end if;
    if new.planned is not null and (tg_op = 'INSERT' or new.planned is distinct from old.planned) then
      perform sirh.notify(new.emp, 'info', 'echeance', 'Rendez-vous prévu le ' || sirh.fd(new.planned) || ' pour votre ' || lbl || '.', '#espace');
    end if;
  end if;
  return null;
end $$;
drop trigger if exists hab_notif on sirh.habilitations; drop trigger if exists ent_notif on sirh.entretiens;
create trigger hab_notif after insert or update on sirh.habilitations for each row execute function sirh.notif_hab();
create trigger ent_notif after insert or update on sirh.entretiens for each row execute function sirh.notif_hab();

-- échéances proches ou dépassées (visite médicale, habilitations) : une notification par échéance, sans doublon
create or replace function sirh.notif_echeances() returns int language plpgsql security definer set search_path = sirh as $$
declare n int := 0; h record; msg text; lbl text;
begin
  for h in select distinct on (emp, kind) * from habilitations order by emp, kind, expire desc loop
    if h.expire > sirh.today() + 60 then continue; end if;
    lbl := case when h.kind = 'vm' then 'Votre visite médicale' else 'Votre habilitation « ' || h.label || ' »' end;
    msg := case when h.expire < sirh.today() then lbl || case when h.kind = 'vm' then ' devait avoir lieu avant le ' else ' a expiré le ' end || sirh.fd(h.expire) || '.'
              else lbl || case when h.kind = 'vm' then ' est à passer avant le ' else ' expire le ' end || sirh.fd(h.expire) || '.' end
         || case when h.planned is not null then ' Rendez-vous prévu le ' || sirh.fd(h.planned) || '.' else ' Le service RH vous proposera un rendez-vous.' end;
    if not exists(select 1 from notifs n2 where n2.emp = h.emp and n2.t = msg) then
      insert into notifs(emp, ts, k, cat, t, go) values (h.emp, now() - make_interval(hours => (abs(hashtext(h.emp || h.kind)) % 30)), case when h.expire < sirh.today() then 'ko' else 'att' end, 'echeance', msg, '#espace');
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function sirh.notif_echeances() from public, anon, authenticated;
grant execute on function sirh.notif_echeances() to service_role;

-- historique de démonstration : les 30 derniers jours, reconstitués à partir du jeu de données
create or replace function sirh.notifs_seed() returns void language plpgsql security definer set search_path = sirh as $$
declare t0 date := sirh.today() - 30;
begin
  delete from notifs where true;
  -- décisions sur les absences
  insert into notifs(emp, ts, k, cat, t, go)
  select a.emp, least(now() - interval '20 minutes', (a.cree + 1 + (a.id % 2)::int)::timestamp at time zone 'Europe/Paris' + make_interval(hours => 8 + (a.id % 9)::int, mins => (a.id % 60)::int)),
    case when a.statut = 'Validée' then 'ok' else 'ko' end, 'demande',
    'Votre demande « ' || case a.type when 'CP' then 'Congés payés' when 'RTT' then 'RTT' when 'TT' then 'Télétravail' when 'EM' then 'Enfant malade' when 'FOR' then 'Formation' else 'Absence' end || ' » ' ||
    case when a.debut = a.fin then 'du ' || sirh.fd(a.debut) else 'du ' || sirh.fd(a.debut) || ' au ' || sirh.fd(a.fin) end || ' a été ' || case when a.statut = 'Validée' then 'validée' else 'refusée' end ||
    ' par ' || coalesce(sirh.full_name(a.par), 'le service RH') || case when a.statut = 'Refusée' and coalesce(a.motif,'') <> '' then ' · motif : ' || a.motif else '' end || '.', '#conges'
  from absences a where a.statut in ('Validée','Refusée') and a.type <> 'MAL' and a.cree >= t0 and coalesce(a.par,'') not in ('', a.emp);
  -- demandes en attente, chez le manager
  insert into notifs(emp, ts, k, cat, t, go)
  select e.manager, least(now() - interval '10 minutes', a.cree::timestamp at time zone 'Europe/Paris' + make_interval(hours => 8 + (a.id % 10)::int, mins => (a.id % 60)::int)), 'att', 'validation',
    'Nouvelle demande de ' || e.prenom || ' ' || e.nom || ' à valider : ' || case when a.type in ('EM','MAL') then 'absence' when a.type = 'CP' then 'congés payés' when a.type = 'TT' then 'télétravail' when a.type = 'FOR' then 'formation' else lower(a.type) end || ' ' ||
    case when a.debut = a.fin then 'le ' || sirh.fd(a.debut) else 'du ' || sirh.fd(a.debut) || ' au ' || sirh.fd(a.fin) end || '.', '#conges'
  from absences a join employees e on e.id = a.emp where a.statut = 'En attente' and e.manager is not null and a.cree >= t0;
  -- heures supplémentaires
  insert into notifs(emp, ts, k, cat, t, go)
  select x.emp, least(now() - interval '15 minutes', (x.cree + 1)::timestamp at time zone 'Europe/Paris' + make_interval(hours => 9 + (x.id % 8)::int, mins => (x.id % 60)::int)),
    case when x.statut = 'Validée' then 'ok' else 'ko' end, 'heures',
    'Vos heures supplémentaires du ' || sirh.fd(x.date) || ' (' || sirh.num(x.h) || ' h) ont été ' || case when x.statut = 'Validée' then 'validées' else 'refusées' end ||
    ' par ' || coalesce(sirh.full_name(x.par), 'le service RH') || case when x.statut = 'Refusée' and coalesce(x.mot,'') <> '' then ' · motif : ' || x.mot else '' end || '.', '#heures'
  from heures_sup x where x.statut in ('Validée','Refusée') and x.cree >= t0 and coalesce(x.par,'') not in ('', x.emp);
  insert into notifs(emp, ts, k, cat, t, go)
  select e.manager, least(now() - interval '5 minutes', x.cree::timestamp at time zone 'Europe/Paris' + make_interval(hours => 8 + (x.id % 10)::int, mins => (x.id % 60)::int)), 'att', 'validation',
    e.prenom || ' ' || e.nom || ' a déclaré ' || sirh.num(x.h) || ' h supplémentaires le ' || sirh.fd(x.date) || ' : à valider.', '#heures'
  from heures_sup x join employees e on e.id = x.emp where x.statut = 'En attente' and e.manager is not null and x.cree >= t0;
  -- délégations
  insert into notifs(emp, ts, k, cat, t, go)
  select d.to_emp, least(now() - interval '30 minutes', d.cree::timestamp at time zone 'Europe/Paris' + interval '10 hours'), 'info', 'delegation',
    sirh.full_name(d.from_emp) || ' vous a délégué ses validations du ' || sirh.fd(d.debut) || ' au ' || sirh.fd(d.fin) || '.', '#conges'
  from delegations d where not d.rev and d.fin >= sirh.today();
  perform sirh.notif_echeances();
  -- ce qui date de plus de 2 jours est considéré comme déjà lu
  update notifs set lu = true where ts < now() - interval '2 days';
end $$;
revoke all on function sirh.notifs_seed() from public, anon, authenticated;

-- ---------- 11. état de forme du jour (réponse par smiley) ----------
-- Strictement personnel : seule la personne lit et écrit ses réponses. Ni le manager, ni les RH, ni l'administratrice (même en « voir en tant que ») n'y ont accès.
create table if not exists sirh.humeur(emp text not null references sirh.employees(id) on delete cascade, jour date not null default sirh.today(),
  note smallint not null check (note between 1 and 5), ts timestamptz not null default now(), primary key (emp, jour));
alter table sirh.humeur enable row level security;
drop policy if exists hum_own on sirh.humeur;
create policy hum_own on sirh.humeur for all to authenticated using (emp = sirh.me() and sirh.view_as() is null)
  with check (emp = sirh.me() and sirh.view_as() is null and jour = sirh.today());
revoke all on sirh.humeur from anon, authenticated;
grant select, insert, update on sirh.humeur to authenticated; grant all on sirh.humeur to service_role;
create or replace function sirh.check_humeur() returns trigger language plpgsql as $$
begin
  if sirh.seeding() then return new; end if;
  new.jour := sirh.today(); new.ts := now();
  if tg_op = 'UPDATE' and old.jour <> sirh.today() then raise exception 'Seule la réponse du jour peut être modifiée.'; end if;
  return new;
end $$;
drop trigger if exists hum_check on sirh.humeur;
create trigger hum_check before insert or update on sirh.humeur for each row execute function sirh.check_humeur();
-- historique de démonstration : les 15 derniers jours ouvrés, sans la journée en cours (chacun répond lui-même aujourd'hui)
create or replace function sirh.humeur_seed() returns void language plpgsql security definer set search_path = sirh as $$
declare was text := coalesce(current_setting('sirh.seeding', true), '');
begin
  perform set_config('sirh.seeding', 'on', true);
  delete from humeur where true;
  insert into humeur(emp, jour, note, ts)
  select e.id, g::date, 1 + (abs(hashtext(e.id || g::date::text)) % 100 + 35) / 27,
         (g::date + time '08:30' + make_interval(mins => abs(hashtext(e.id)) % 180)) at time zone 'Europe/Paris'
  from employees e cross join generate_series(sirh.today() - 21, sirh.today() - 1, interval '1 day') g
  where sirh.is_wd(g::date, false) and abs(hashtext(e.id || g::date::text || 'r')) % 10 < 7;
  perform set_config('sirh.seeding', was, true);
end $$;
revoke all on function sirh.humeur_seed() from public, anon, authenticated;

-- 12. pilotage : page « Nouveautés » (comptes rendus de la cheffe de projet de nuit) et boîte à idées de l'administratrice
--     Ces deux tables ne sont jamais remises à zéro par la démo.
create table if not exists sirh.nouveautes(id bigint generated always as identity primary key, jour date not null default sirh.today(),
  ts timestamptz not null default now(), titre text not null, quoi text not null default '', pourquoi text not null default '',
  recette text not null default '', statut text not null default 'publie' check (statut in ('publie','echec','non_publie')), idee bigint);
alter table sirh.nouveautes enable row level security;
drop policy if exists nv_read on sirh.nouveautes;
create policy nv_read on sirh.nouveautes for select to authenticated using (true);
revoke all on sirh.nouveautes from anon, authenticated;
grant select on sirh.nouveautes to authenticated; grant all on sirh.nouveautes to service_role;
create table if not exists sirh.idees(id bigint generated always as identity primary key, ts timestamptz not null default now(),
  texte text not null check (length(btrim(texte)) between 3 and 500), genre text not null default 'idee' check (genre in ('idee','jamais')),
  statut text not null default 'nouvelle' check (statut in ('nouvelle','en_cours','faite','refusee','retiree')), note text not null default '');
alter table sirh.idees enable row level security;
drop policy if exists id_admin on sirh.idees;
create policy id_admin on sirh.idees for all to authenticated using (sirh.admin_free()) with check (sirh.admin_free());
revoke all on sirh.idees from anon, authenticated;
grant select, insert, update(texte, genre, statut) on sirh.idees to authenticated; grant all on sirh.idees to service_role;
create or replace function sirh.check_idee() returns trigger language plpgsql as $$
begin
  if coalesce(auth.jwt()->>'role','') = 'service_role' then return new; end if;
  if tg_op = 'INSERT' then new.statut := 'nouvelle'; new.note := ''; new.ts := now(); return new; end if;
  -- l'administratrice peut seulement retirer une idée encore en attente, ou corriger son texte tant qu'elle n'est pas traitée
  if old.statut <> 'nouvelle' then raise exception 'Cette idée est déjà prise en charge.'; end if;
  if new.statut not in ('nouvelle','retiree') then raise exception 'Statut non autorisé.'; end if;
  new.note := old.note; new.ts := old.ts; return new;
end $$;
drop trigger if exists idee_check on sirh.idees;
create trigger idee_check before insert or update on sirh.idees for each row execute function sirh.check_idee();

-- 13. Présentations : diaporamas construits à partir des indicateurs (page Présentations).
-- Chacun ne voit et ne modifie que les siens. Non remis à zéro par la démo, pour que le travail soit conservé.
create table if not exists sirh.presentations(id bigint generated always as identity primary key, emp text not null default sirh.me(),
  nom text not null check (char_length(btrim(nom)) between 1 and 80), comite text not null check (comite in ('codir','managers','cse','libre')),
  v jsonb not null default '{}'::jsonb check (jsonb_typeof(v) = 'object' and octet_length(v::text) <= 30000),
  cree timestamptz not null default now(), updated timestamptz not null default now());
alter table sirh.presentations enable row level security;
drop policy if exists pres_own on sirh.presentations;
create policy pres_own on sirh.presentations for all to authenticated
  using (emp = sirh.me()) with check (emp = sirh.me() and sirh.view_as() is null);
revoke all on sirh.presentations from anon, authenticated;
grant select, insert, update(nom, comite, v), delete on sirh.presentations to authenticated; grant all on sirh.presentations to service_role;
create or replace function sirh.check_pres() returns trigger language plpgsql as $$
begin
  if coalesce(auth.jwt()->>'role','') = 'service_role' then return new; end if;
  if tg_op = 'INSERT' then
    new.emp := sirh.me(); new.cree := now();
    if (select count(*) from sirh.presentations where emp = new.emp) >= 30 then raise exception 'Trente présentations au plus : supprimez-en une.'; end if;
  end if;
  if jsonb_typeof(coalesce(new.v->'slides','[]')) <> 'array' or jsonb_array_length(coalesce(new.v->'slides','[]')) > 40 then
    raise exception 'Une présentation compte 40 diapositives au plus.'; end if;
  new.updated := now();
  return new;
end $$;
drop trigger if exists pres_check on sirh.presentations;
create trigger pres_check before insert or update on sirh.presentations for each row execute function sirh.check_pres();

-- ---------- 14. recrutement : postes (demande du manager, validation de la direction) et candidatures ----------
-- Toutes les écritures passent par des fonctions qui contrôlent le rôle ; les tables ne sont qu'en lecture (selon les droits).
-- Les salariés embauchés depuis la démo portent recrue = true : la remise à zéro les efface.
alter table sirh.employees add column if not exists recrue boolean not null default false;
create table if not exists sirh.postes(id bigint generated always as identity primary key,
  titre text not null check (char_length(btrim(titre)) between 2 and 80), dept text not null, site text not null,
  manager text not null references sirh.employees(id), contrat text not null default 'CDI' check (contrat in ('CDI','CDD')),
  temps text not null default 'Temps plein' check (temps in ('Temps plein','Temps partiel')), csp text not null check (csp in ('Ouvrier','Employé','Agent de maîtrise','Cadre')),
  smin numeric not null check (smin > 0), smax numeric not null, motif text not null default 'creation' check (motif in ('creation','remplacement')),
  descr text not null default '' check (char_length(descr) <= 1500),
  statut text not null default 'demande' check (statut in ('demande','ouvert','refuse','pourvu','clos')),
  cree date not null default sirh.today(), par text not null default sirh.me(), decide_le date, decide_par text, decision text not null default '',
  ouvert_le date, pourvu_le date, check (smax >= smin));
create table if not exists sirh.candidats(id bigint generated always as identity primary key, poste bigint not null references sirh.postes(id) on delete cascade,
  prenom text not null, nom text not null, email text not null default '', source text not null default 'Site carrière'
    check (source in ('Site carrière','LinkedIn','France Travail','Cooptation','Cabinet','Candidature spontanée')),
  etape text not null default 'recu' check (etape in ('recu','preselection','entretien','offre','embauche','refuse')),
  recu date not null default sirh.today(), maj date not null default sirh.today(), refus_le date, motif_refus text not null default '',
  note smallint check (note between 1 and 4), avis text not null default '' check (char_length(avis) <= 600), avis_par text,
  hist jsonb not null default '[]'::jsonb, emp text, arrivee jsonb not null default '[]'::jsonb, anonyme boolean not null default false);
create index if not exists candidats_poste on sirh.candidats(poste);
alter table sirh.postes enable row level security; alter table sirh.candidats enable row level security;
drop policy if exists po_read on sirh.postes;
create policy po_read on sirh.postes for select to authenticated using (sirh.is_staff() or sirh.has_role('direction') or manager = sirh.me());
drop policy if exists ca_read on sirh.candidats;
-- le manager ne voit les candidats de ses postes qu'à partir de la présélection
create policy ca_read on sirh.candidats for select to authenticated using (sirh.is_staff() or sirh.has_role('direction')
  or (etape <> 'recu' and exists(select 1 from sirh.postes p where p.id = poste and p.manager = sirh.me())));
revoke all on sirh.postes, sirh.candidats from anon, authenticated;
grant select on sirh.postes, sirh.candidats to authenticated; grant all on sirh.postes, sirh.candidats to service_role;

create or replace function sirh.rec_ecrit() returns void language plpgsql stable as $$
begin if sirh.view_as() is not null then raise exception 'Lecture seule en « voir en tant que ».'; end if; end $$;
create or replace function sirh.rec_hist(h jsonb, e text) returns jsonb language sql stable as $$
  select h || jsonb_build_array(jsonb_build_object('e', e, 'd', sirh.today(), 'par', sirh.me())) $$;

-- demande de recrutement : par un manager pour son équipe, ou par les RH pour un manager
create or replace function sirh.rec_demander(titre text, dept text, site text, csp text, contrat text, temps text, smin numeric, smax numeric, motif text, descr text, manager text default null)
returns bigint language plpgsql security definer set search_path = sirh as $$
declare m text := coalesce(nullif(manager,''), sirh.me()); i bigint;
begin
  perform sirh.rec_ecrit();
  if not (sirh.is_staff() or (m = sirh.me() and exists(select 1 from employees where employees.manager = m))) then raise exception 'Seuls un manager (pour son équipe) ou les RH peuvent demander un recrutement.'; end if;
  if not exists(select 1 from employees where id = m) then raise exception 'Manager inconnu.'; end if;
  insert into postes(titre, dept, site, manager, csp, contrat, temps, smin, smax, motif, descr, par)
  values (btrim(titre), dept, site, m, csp, contrat, temps, smin, smax, motif, coalesce(descr,''), sirh.me()) returning id into i;
  perform sirh.audit('Demande de recrutement', m, btrim(titre) || ' · ' || dept || ' · ' || site);
  return i;
end $$;
-- décision de la direction
create or replace function sirh.rec_decider(p bigint, ok boolean, commentaire text default '') returns void language plpgsql security definer set search_path = sirh as $$
declare r postes;
begin
  perform sirh.rec_ecrit();
  if not sirh.has_role('direction') then raise exception 'Seule la direction valide les demandes de recrutement.'; end if;
  select * into r from postes where id = p for update; if r.id is null then raise exception 'Poste introuvable.'; end if;
  if r.statut <> 'demande' then raise exception 'Cette demande a déjà été traitée.'; end if;
  update postes set statut = case when ok then 'ouvert' else 'refuse' end, decide_le = sirh.today(), decide_par = sirh.me(), decision = coalesce(commentaire,''),
    ouvert_le = case when ok then sirh.today() end where id = p;
  perform sirh.audit(case when ok then 'Recrutement validé' else 'Recrutement refusé' end, r.manager, r.titre || coalesce(nullif(' · ' || commentaire, ' · '), ''));
end $$;
create or replace function sirh.rec_clore(p bigint) returns void language plpgsql security definer set search_path = sirh as $$
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  update postes set statut = 'clos' where id = p and statut = 'ouvert'; if not found then raise exception 'Seul un poste ouvert peut être clos.'; end if;
  perform sirh.audit('Poste clos sans embauche', (select manager from postes where id = p), (select titre from postes where id = p));
end $$;
create or replace function sirh.rec_candidat(p bigint, prenom text, nom text, email text, source text) returns bigint language plpgsql security definer set search_path = sirh as $$
declare i bigint;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if not exists(select 1 from postes where id = p and statut = 'ouvert') then raise exception 'Le poste doit être ouvert pour recevoir des candidatures.'; end if;
  if char_length(btrim(prenom)) < 1 or char_length(btrim(nom)) < 1 then raise exception 'Prénom et nom obligatoires.'; end if;
  insert into candidats(poste, prenom, nom, email, source, hist) values (p, btrim(prenom), btrim(nom), coalesce(btrim(email),''), source, sirh.rec_hist('[]','recu')) returning id into i;
  perform sirh.audit('Candidature enregistrée', (select manager from postes where id = p), btrim(prenom) || ' ' || btrim(nom) || ' · ' || (select titre from postes where id = p));
  return i;
end $$;
-- déplacer une candidature (RH) ; l'embauche passe par rec_embaucher
create or replace function sirh.rec_etape(c bigint, etape text, motif text default '') returns void language plpgsql security definer set search_path = sirh as $$
declare r candidats; po postes;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into r from candidats where id = c for update; if r.id is null then raise exception 'Candidature introuvable.'; end if;
  select * into po from postes where id = r.poste;
  if etape not in ('recu','preselection','entretien','offre','refuse') then raise exception 'Étape non autorisée.'; end if;
  if r.etape = 'embauche' then raise exception 'Candidat déjà embauché.'; end if;
  if r.anonyme then raise exception 'Candidature anonymisée.'; end if;
  if po.statut <> 'ouvert' and etape <> 'refuse' then raise exception 'Le poste n''est plus ouvert.'; end if;
  if etape = 'refuse' and char_length(btrim(coalesce(motif,''))) < 3 then raise exception 'Indiquez le motif du refus.'; end if;
  update candidats set etape = rec_etape.etape, maj = sirh.today(), hist = sirh.rec_hist(r.hist, rec_etape.etape),
    refus_le = case when rec_etape.etape = 'refuse' then sirh.today() end, motif_refus = case when rec_etape.etape = 'refuse' then btrim(motif) else '' end where id = c;
  perform sirh.audit('Candidature : ' || case etape when 'recu' then 'reçue' when 'preselection' then 'présélection' when 'entretien' then 'entretien' when 'offre' then 'offre' else 'refusée' end,
    po.manager, r.prenom || ' ' || r.nom || ' · ' || po.titre);
end $$;
-- avis du manager après entretien (ou des RH)
create or replace function sirh.rec_avis(c bigint, note int, avis text) returns void language plpgsql security definer set search_path = sirh as $$
declare r candidats; po postes;
begin
  perform sirh.rec_ecrit();
  select * into r from candidats where id = c; if r.id is null then raise exception 'Candidature introuvable.'; end if; select * into po from postes where id = r.poste;
  if not (sirh.is_staff() or po.manager = sirh.me()) then raise exception 'Seuls le manager du poste et les RH donnent un avis.'; end if;
  if r.etape not in ('entretien','offre') then raise exception 'L''avis se donne après l''entretien.'; end if;
  update candidats set note = rec_avis.note, avis = btrim(coalesce(rec_avis.avis,'')), avis_par = sirh.me(), maj = sirh.today() where id = c;
  perform sirh.audit('Avis sur un candidat', po.manager, r.prenom || ' ' || r.nom || ' · ' || note || '/4');
end $$;
-- embauche : crée la fiche salarié (rattachée au manager du poste), pourvoit le poste, prépare la liste d'arrivée
create or replace function sirh.rec_embaucher(c bigint, entree date, salaire numeric) returns text language plpgsql security definer set search_path = sirh as $$
declare r candidats; po postes; e text; n int; mail text;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into r from candidats where id = c for update; if r.id is null then raise exception 'Candidature introuvable.'; end if;
  select * into po from postes where id = r.poste for update;
  if r.etape <> 'offre' then raise exception 'Seul un candidat au stade de l''offre peut être embauché.'; end if;
  if po.statut <> 'ouvert' then raise exception 'Le poste n''est plus ouvert.'; end if;
  if entree is null or entree < sirh.today() then raise exception 'La date d''entrée doit être aujourd''hui ou plus tard.'; end if;
  if salaire is null or salaire <= 0 then raise exception 'Indiquez le salaire annuel brut.'; end if;
  select coalesce(max(substr(id,2)::int), 9000) + 1 into n from employees where id ~ '^S9[0-9]{3}$';
  e := 'S' || n;
  mail := lower(translate(r.prenom || '.' || r.nom || '.' || n, 'àâäéèêëîïôöùûüçÀÂÄÉÈÊËÎÏÔÖÙÛÜÇ '' ', 'aaaeeeeiioouuucAAAEEEEIIOOUUUC--')) || '@silvaro.fr';
  insert into employees(id, prenom, nom, sexe, dept, site, poste, csp, contrat, temps, entree, manager, email, cp, recrue)
  values (e, r.prenom, r.nom, null, po.dept, po.site, po.titre, po.csp, po.contrat, po.temps, entree, po.manager, mail, 0, true);
  insert into employees_private(id, naissance, salaire) values (e, null, salaire);
  update candidats set etape = 'embauche', emp = e, maj = sirh.today(), hist = sirh.rec_hist(r.hist, 'embauche'),
    arrivee = '[]'::jsonb
  where id = c;
  update postes set statut = 'pourvu', pourvu_le = sirh.today() where id = po.id;
  perform sirh.audit('Embauche', e, r.prenom || ' ' || r.nom || ' · ' || po.titre || ' · entrée le ' || to_char(entree,'DD/MM/YYYY'));
  -- le parcours d'arrivée part tout seul (section 19)
  if to_regclass('sirh.parcours') is not null then perform sirh.parc_prevenir(sirh.parc_creer(e, 'arrivee', null, sirh.parc_dates_arrivee(e))); end if;
  return e;
end $$;
create or replace function sirh.rec_tache(c bigint, i int, fait boolean) returns void language plpgsql security definer set search_path = sirh as $$
declare r candidats; po postes;
begin
  perform sirh.rec_ecrit();
  select * into r from candidats where id = c; if r.id is null or r.etape <> 'embauche' then raise exception 'Aucune arrivée à préparer.'; end if; select * into po from postes where id = r.poste;
  if not (sirh.is_staff() or po.manager = sirh.me()) then raise exception 'Seuls le manager et les RH suivent l''arrivée.'; end if;
  if i < 0 or i >= jsonb_array_length(r.arrivee) then raise exception 'Tâche inconnue.'; end if;
  update candidats set arrivee = jsonb_set(arrivee, array[i::text,'f'], to_jsonb(fait)) where id = c;
end $$;
-- RGPD : un candidat non retenu est anonymisé au plus tard 2 ans après le refus (recommandation CNIL)
create or replace function sirh.rec_anonymiser(c bigint default null) returns int language plpgsql security definer set search_path = sirh as $$
declare n int;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  update candidats set prenom = 'Candidat', nom = 'anonymisé', email = '', avis = '', motif_refus = case when motif_refus = '' then '' else 'Motif effacé' end, anonyme = true
  where etape = 'refuse' and not anonyme and (id = c or (c is null and refus_le <= sirh.today() - interval '2 years'));
  get diagnostics n = row_count;
  if n = 0 and c is not null then raise exception 'Seule une candidature refusée peut être anonymisée.'; end if;
  perform sirh.audit('Anonymisation RGPD', '', n || ' candidature' || case when n > 1 then 's' else '' end);
  return n;
end $$;
revoke all on function sirh.rec_demander(text,text,text,text,text,text,numeric,numeric,text,text,text), sirh.rec_decider(bigint,boolean,text), sirh.rec_clore(bigint),
  sirh.rec_candidat(bigint,text,text,text,text), sirh.rec_etape(bigint,text,text), sirh.rec_avis(bigint,int,text), sirh.rec_embaucher(bigint,date,numeric),
  sirh.rec_tache(bigint,int,boolean), sirh.rec_anonymiser(bigint) from public, anon;
grant execute on function sirh.rec_demander(text,text,text,text,text,text,numeric,numeric,text,text,text), sirh.rec_decider(bigint,boolean,text), sirh.rec_clore(bigint),
  sirh.rec_candidat(bigint,text,text,text,text), sirh.rec_etape(bigint,text,text), sirh.rec_avis(bigint,int,text), sirh.rec_embaucher(bigint,date,numeric),
  sirh.rec_tache(bigint,int,boolean), sirh.rec_anonymiser(bigint) to authenticated;

-- jeu de démo du recrutement, daté par rapport au jour (noms fictifs) ; efface aussi les salariés embauchés pendant la démo
create or replace function sirh.recrut_seed() returns void language plpgsql security definer set search_path = sirh as $$
declare t date := sirh.today(); pr text[] := array['Inès','Hugo','Lina','Malo','Chloé','Nolan','Jade','Sacha','Lou','Ethan','Maëlle','Timéo','Rose','Axel','Anaïs','Yanis','Margaux','Léon','Elsa','Gabin','Zoé','Arthur','Clara','Noé','Agathe','Mathis','Léna','Robin','Iris','Simon','Alice','Victor','Romane','Jules','Capucine','Eliott','Louna','Basile','Mila','Paul'];
  nm text[] := array['Lemaire','Barbier','Colin','Gauthier','Perrin','Renaud','Masson','Marchand','Dumont','Lefèvre','Rolland','Hamel','Brun','Faure','Giraud','Hubert','Joly','Leclerc','Meunier','Noël','Olivier','Poulain','Riviere','Schmitt','Tessier','Vidal','Weber','Aubert','Bertin','Carré'];
  src text[] := array['Site carrière','LinkedIn','France Travail','Cooptation','Cabinet','Candidature spontanée','LinkedIn','Site carrière'];
  et text[]; p bigint; k int := 0; i int; d int; e text; po record;
begin
  delete from candidats where true; delete from postes where true;
  delete from veille where emp in (select id from employees where recrue) or mgr in (select id from employees where recrue);
  delete from veille_notes where mgr in (select id from employees where recrue);
  delete from absences where emp in (select id from employees where recrue); delete from heures_sup where emp in (select id from employees where recrue);
  delete from documents where emp in (select id from employees where recrue); delete from doc_requests where emp in (select id from employees where recrue);
  delete from habilitations where emp in (select id from employees where recrue); delete from entretiens where emp in (select id from employees where recrue);
  delete from delegations where from_emp in (select id from employees where recrue) or to_emp in (select id from employees where recrue);
  delete from employees where recrue;
  -- postes : (titre, dept, site, manager, csp, contrat, statut, ouvert il y a n jours, smin, smax, motif)
  for po in select * from (values
    ('Cariste',                         'Logistique','Valence','S0575','Ouvrier','CDI','ouvert', 34, 24000, 27000,'remplacement'),
    ('Préparateur de commandes',        'Logistique','Valence','S0575','Ouvrier','CDD','demande', 0, 23000, 25000,'creation'),
    ('Commercial terrain',              'Commercial','Lyon',  'S0325','Employé','CDI','ouvert', 52, 32000, 38000,'creation'),
    ('Ingénieur R&D mobilier',          'R&D',       'Lyon',  'S0356','Cadre','CDI','ouvert', 21, 42000, 50000,'creation'),
    ('Développeur web',                 'IT',        'Lyon',  'S0424','Cadre','CDI','demande', 0, 40000, 48000,'creation'),
    ('Responsable d''atelier',          'Production','Saint-Étienne','S0054','Agent de maîtrise','CDI','pourvu', 95, 34000, 39000,'remplacement'),
    ('Contrôleur qualité',              'Qualité',   'Saint-Étienne','S0250','Agent de maîtrise','CDI','pourvu', 140, 30000, 34000,'creation'),
    ('Chargé de communication',         'Marketing', 'Lyon',  'S0345','Employé','CDD','refuse', 0, 28000, 31000,'creation'),
    ('Comptable fournisseurs',          'Finance',   'Lyon',  'S0396','Employé','CDI','pourvu', 900, 29000, 33000,'remplacement')
  ) v(titre, dept, site, mgr, csp, contrat, statut, age, smin, smax, motif) loop
    insert into postes(titre, dept, site, manager, csp, contrat, smin, smax, motif, statut, cree, par, decide_le, decide_par, ouvert_le, pourvu_le, decision, descr)
    values (po.titre, po.dept, po.site, po.mgr, po.csp, po.contrat, po.smin, po.smax, po.motif, po.statut,
      t - po.age - case when po.statut = 'demande' then 2 else 6 end, po.mgr,
      case when po.statut <> 'demande' then t - po.age - case when po.statut = 'refuse' then 3 else 0 end end, case when po.statut <> 'demande' then 'S0445' end,
      case when po.statut in ('ouvert','pourvu') then t - po.age end,
      case when po.statut = 'pourvu' then t - po.age + case when po.age > 500 then 48 else 41 + (po.age % 9) end end,
      case when po.statut = 'refuse' then 'Budget non prévu cette année : à reprendre au prochain exercice.' else '' end,
      'Rattaché(e) à ' || sirh.full_name(po.mgr) || ', vous rejoignez l''équipe ' || po.dept || ' du site de ' || po.site || '.')
    returning id into p;
    if po.statut in ('ouvert','pourvu') then
      et := case po.titre
        when 'Cariste' then array['recu','recu','recu','preselection','preselection','entretien','entretien','offre','refuse','refuse']
        when 'Commercial terrain' then array['recu','recu','preselection','preselection','entretien','refuse','refuse','refuse']
        when 'Ingénieur R&D mobilier' then array['recu','recu','recu','preselection','entretien','refuse']
        else array['embauche','refuse','refuse','refuse','refuse'] end;
      for i in 1 .. array_length(et,1) loop
        k := k + 1; d := least(greatest(po.age - 3 - (k * 7) % (greatest(po.age,8) - 4), 1), po.age);
        insert into candidats(poste, prenom, nom, email, source, etape, recu, maj, refus_le, motif_refus, note, avis, avis_par, hist)
        values (p, pr[1 + (k * 7) % 40], nm[1 + (k * 11) % 30], lower(translate(pr[1 + (k * 7) % 40] || '.' || nm[1 + (k * 11) % 30], 'àâäéèêëîïôöùûüç', 'aaaeeeeiioouuuc')) || '@exemple.fr',
          src[1 + (k * 3) % 8], et[i], t - d, t - greatest(d / 3, 0),
          case when et[i] = 'refuse' then t - greatest(d / 3, 0) end,
          case when et[i] = 'refuse' then (array['Expérience insuffisante sur le poste','Prétentions salariales hors budget','Candidat retenu sur un autre profil','Désistement du candidat'])[1 + k % 4] else '' end,
          case when et[i] in ('entretien','offre','embauche') then 2 + k % 3 end,
          case when et[i] in ('entretien','offre','embauche') then (array['Bonne connaissance du métier, à l''aise avec l''équipe.','Profil solide, quelques réserves sur la disponibilité.','Très bon échange, motivation évidente.'])[1 + k % 3] else '' end,
          case when et[i] in ('entretien','offre','embauche') then po.mgr end,
          (select jsonb_agg(jsonb_build_object('e', s, 'd', t - d + (o::int - 1) * greatest(d / 5, 1), 'par', 'S0406')) from unnest(
            case et[i] when 'recu' then array['recu'] when 'preselection' then array['recu','preselection'] when 'entretien' then array['recu','preselection','entretien']
              when 'offre' then array['recu','preselection','entretien','offre'] when 'embauche' then array['recu','preselection','entretien','offre','embauche']
              else array['recu','refuse'] end) with ordinality as x(s, o)));
      end loop;
    end if;
  end loop;
  -- candidats refusés depuis plus de 2 ans (poste pourvu il y a 900 jours) : à anonymiser au titre du RGPD
  update candidats c set recu = p.ouvert_le + (c.id % 10)::int, maj = p.ouvert_le + 30,
    refus_le = case when c.etape = 'refuse' then p.ouvert_le + 30 end,
    hist = case when c.etape = 'refuse' then jsonb_build_array(jsonb_build_object('e','recu','d',p.ouvert_le + (c.id % 10)::int,'par','S0406'), jsonb_build_object('e','refuse','d',p.ouvert_le + 30,'par','S0406'))
      else (select jsonb_agg(jsonb_set(h, '{d}', to_jsonb(p.ouvert_le + 3 + (o::int - 1) * 9))) from jsonb_array_elements(c.hist) with ordinality as x(h, o)) end
  from postes p where p.id = c.poste and p.titre = 'Comptable fournisseurs';
end $$;
revoke all on function sirh.recrut_seed() from public, anon, authenticated;

-- rôles désignés par l'administratrice (section 17) : définis ici car la transparence s'en sert
create or replace function sirh.def_roles() returns jsonb language sql immutable as $$ select '{"arbitre":null,"cse":["S0172"]}'::jsonb $$;
create or replace function sirh.roles_cfg() returns jsonb language sql stable security definer set search_path = sirh as $$
  select sirh.def_roles() || coalesce((select v from settings where k = 'roles'), '{}'::jsonb) $$;
create or replace function sirh.is_cse() returns boolean language sql stable security definer set search_path = sirh as $$
  select sirh.me() is not null and coalesce(sirh.roles_cfg()->'cse', '[]'::jsonb) ? sirh.me() $$;
revoke all on function sirh.def_roles(), sirh.roles_cfg(), sirh.is_cse() from public, anon;
grant execute on function sirh.def_roles(), sirh.roles_cfg(), sirh.is_cse() to authenticated;

-- =====================================================================
-- 15. Transparence salariale (directive (UE) 2023/970)
-- grille de classification lisible par tous (art. 6), droit à l'information (art. 7), rapport des écarts (art. 9)
-- =====================================================================
create table if not exists sirh.ts_grille (
  csp text primary key check (csp in ('Ouvrier','Employé','Agent de maîtrise','Cadre')),
  niveau int not null, smin numeric not null, smax numeric not null, criteres text not null default '',
  maj date not null default sirh.today(), maj_par text);
create table if not exists sirh.ts_demandes (
  id bigint generated by default as identity primary key,
  emp text not null references sirh.employees(id) on delete cascade,
  cree date not null default sirh.today(), echeance date not null,
  statut text not null default 'attente' check (statut in ('attente','repondue')),
  repondu_le date, repondu_par text, reponse jsonb);
alter table sirh.ts_grille enable row level security; alter table sirh.ts_demandes enable row level security;
drop policy if exists tg_read on sirh.ts_grille; create policy tg_read on sirh.ts_grille for select to authenticated using (true);
drop policy if exists td_read on sirh.ts_demandes; create policy td_read on sirh.ts_demandes for select to authenticated using (emp = sirh.me() or sirh.is_staff());
revoke all on sirh.ts_grille, sirh.ts_demandes from anon, authenticated;
grant select on sirh.ts_grille, sirh.ts_demandes to authenticated;
grant all on sirh.ts_grille, sirh.ts_demandes to service_role;

-- statistiques d'un groupe de salaires par sexe ; masquées si moins de 5 personnes d'un sexe
create or replace function sirh.ts_stats(c text default null) returns jsonb language sql stable security definer set search_path = sirh as $$
  with s as (select e.sexe, p.salaire from employees e join employees_private p on p.id = e.id where (c is null or e.csp = c) and p.salaire is not null),
  a as (select count(*) filter (where sexe = 'F') nf, count(*) filter (where sexe = 'H') nh,
    round(avg(salaire) filter (where sexe = 'F')) mf, round(avg(salaire) filter (where sexe = 'H')) mh,
    round((percentile_cont(.5) within group (order by salaire) filter (where sexe = 'F'))::numeric) df,
    round((percentile_cont(.5) within group (order by salaire) filter (where sexe = 'H'))::numeric) dh from s)
  select case when nf < 5 or nh < 5 then jsonb_build_object('nf', nf, 'nh', nh, 'masque', true)
    else jsonb_build_object('nf', nf, 'nh', nh, 'masque', false, 'moy_f', mf, 'moy_h', mh, 'med_f', df, 'med_h', dh,
      'ecart_moy', round((mh - mf) / nullif(mh,0) * 100, 1), 'ecart_med', round((dh - df) / nullif(dh,0) * 100, 1)) end from a $$;
revoke all on function sirh.ts_stats(text) from public, anon, authenticated;

-- réponse à une demande d'information (art. 7) : niveau individuel + niveaux moyens par sexe de sa catégorie
create or replace function sirh.ts_calc(e text) returns jsonb language sql stable security definer set search_path = sirh as $$
  select jsonb_build_object('csp', x.csp, 'salaire', p.salaire, 'smin', g.smin, 'smax', g.smax, 'niveau', g.niveau,
    'criteres', g.criteres, 'groupe', sirh.ts_stats(x.csp), 'arrete', sirh.today())
  from employees x left join employees_private p on p.id = x.id left join ts_grille g on g.csp = x.csp where x.id = e $$;
revoke all on function sirh.ts_calc(text) from public, anon, authenticated;

create or replace function sirh.ts_grille_maj(c text, smin numeric, smax numeric, criteres text) returns void language plpgsql security definer set search_path = sirh as $$
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if smin is null or smax is null or smin < 0 or smax <= smin then raise exception 'Fourchette invalide : le maximum doit être supérieur au minimum.'; end if;
  if char_length(btrim(coalesce(criteres,''))) < 10 then raise exception 'Décrivez les critères (10 caractères au moins).'; end if;
  update ts_grille set smin = ts_grille_maj.smin, smax = ts_grille_maj.smax, criteres = btrim(ts_grille_maj.criteres), maj = sirh.today(), maj_par = sirh.me() where csp = c;
  if not found then raise exception 'Catégorie inconnue.'; end if;
  perform sirh.audit('Grille de rémunération modifiée', null, c || ' : ' || smin || ' à ' || smax || ' €');
end $$;
-- rapport des écarts (art. 9) : RH, administration, direction
create or replace function sirh.ts_ecarts() returns jsonb language plpgsql stable security definer set search_path = sirh as $$
declare q jsonb; c jsonb;
begin
  if not (sirh.is_staff() or sirh.has_role('direction') or sirh.is_cse()) then raise exception 'Réservé aux RH, à la direction et aux élus du CSE.'; end if;
  select jsonb_agg(jsonb_build_object('q', qn, 'f', f, 'h', h) order by qn) into q from (
    select qn, count(*) filter (where sexe = 'F') f, count(*) filter (where sexe = 'H') h
    from (select e.sexe, ntile(4) over (order by p.salaire) qn from employees e join employees_private p on p.id = e.id where p.salaire is not null) t group by qn) z;
  select jsonb_agg(jsonb_build_object('csp', g.csp, 'niveau', g.niveau) || sirh.ts_stats(g.csp) order by g.niveau) into c from ts_grille g;
  return jsonb_build_object('global', sirh.ts_stats(null), 'quartiles', q, 'categories', c, 'arrete', sirh.today(),
    'hors_grille', case when sirh.is_staff() then (select count(*) from employees e join employees_private p on p.id = e.id join ts_grille g on g.csp = e.csp where p.salaire < g.smin or p.salaire > g.smax) end);
end $$;
grant execute on function sirh.ts_grille_maj(text,numeric,numeric,text), sirh.ts_ecarts() to authenticated;

-- =====================================================================
-- 16. Transparence salariale : circuit complet d'une demande
-- attente (RH instruit) → repondue (le salarié réagit) → close, ou precisions → repondue,
-- ou analyse (contestation) → close (écart justifié) ou arbitrage (revalorisation proposée) → close (validée ou refusée par la direction générale)
-- =====================================================================
alter table sirh.ts_demandes add column if not exists etape_due date;
alter table sirh.ts_demandes add column if not exists question text;
alter table sirh.ts_demandes add column if not exists contestation text;
alter table sirh.ts_demandes add column if not exists constat text;
alter table sirh.ts_demandes add column if not exists propose numeric;
alter table sirh.ts_demandes add column if not exists decision text;
alter table sirh.ts_demandes add column if not exists clos_le date;
alter table sirh.ts_demandes add column if not exists ancien numeric;
alter table sirh.ts_demandes add column if not exists retro_date date;
alter table sirh.ts_demandes add column if not exists retro_montant numeric;
alter table sirh.ts_demandes add column if not exists critere_refus text;
alter table sirh.ts_demandes drop constraint if exists ts_demandes_statut_check;
alter table sirh.ts_demandes add constraint ts_demandes_statut_check check (statut in ('attente','repondue','precisions','analyse','arbitrage','close'));
alter table sirh.ts_demandes drop constraint if exists ts_demandes_decision_check;
alter table sirh.ts_demandes add constraint ts_demandes_decision_check check (decision is null or decision in ('clos','clos_auto','justifie','revalorise','refuse'));
create table if not exists sirh.ts_etapes (
  id bigint generated by default as identity primary key,
  dem bigint not null references sirh.ts_demandes(id) on delete cascade,
  le date not null default sirh.today(), acteur text, etape text not null, texte text not null default '');
alter table sirh.ts_etapes enable row level security;
-- le directeur général arbitre les revalorisations
create or replace function sirh.ts_dg() returns text language sql stable security definer set search_path = sirh as $$
  select coalesce((select e.id from employees e where e.id = sirh.roles_cfg()->>'arbitre' and not e.recrue),
                  (select id from employees where manager is null and not recrue order by id limit 1)) $$;
create or replace function sirh.ts_arbitre() returns boolean language sql stable security definer set search_path = sirh as $$
  select sirh.me() = sirh.ts_dg() or sirh.has_role('admin') $$;
drop policy if exists td_read on sirh.ts_demandes;
create policy td_read on sirh.ts_demandes for select to authenticated using (emp = sirh.me() or sirh.is_staff() or (statut = 'arbitrage' and sirh.ts_arbitre()));
drop policy if exists te_read on sirh.ts_etapes;
create policy te_read on sirh.ts_etapes for select to authenticated using (exists(select 1 from sirh.ts_demandes d where d.id = dem));
revoke all on sirh.ts_etapes from anon, authenticated; grant select on sirh.ts_etapes to authenticated; grant all on sirh.ts_etapes to service_role;
revoke all on function sirh.ts_dg(), sirh.ts_arbitre() from public, anon; grant execute on function sirh.ts_dg(), sirh.ts_arbitre() to authenticated;

create or replace function sirh.ts_step(d bigint, e text, t text default '') returns void language sql security definer set search_path = sirh as $$
  insert into ts_etapes(dem, acteur, etape, texte) values (d, sirh.me(), e, coalesce(t,'')) $$;
revoke all on function sirh.ts_step(bigint,text,text) from public, anon, authenticated;
drop function if exists sirh.ts_notif_rh(text);
drop function if exists sirh.ts_notif_role(text,text,text);
create or replace function sirh.ts_notif_role(rl text, t text, sauf text default null) returns void language plpgsql security definer set search_path = sirh as $$
declare r record;
begin
  for r in select distinct u.raw_app_meta_data->>'emp' e from auth.users u where u.raw_app_meta_data->'roles' ? rl and u.raw_app_meta_data->>'emp' ~ '^S'
    and u.raw_app_meta_data->>'emp' is distinct from sauf loop
    perform sirh.notify(r.e, 'att', 'demande', t, '#transparence'); end loop;
end $$;
create or replace function sirh.ts_notif_rh(t text, sauf text default null) returns void language sql security definer set search_path = sirh as $$
  select sirh.ts_notif_role('rh', t, sauf) $$;
revoke all on function sirh.ts_notif_role(text,text,text), sirh.ts_notif_rh(text,text) from public, anon, authenticated;

-- 1. le salarié demande (un seul dossier ouvert à la fois)
create or replace function sirh.ts_demander() returns bigint language plpgsql security definer set search_path = sirh as $$
declare i bigint; ech date := (sirh.today() + interval '2 months')::date;
begin
  perform sirh.rec_ecrit();
  if sirh.me() is null or not exists(select 1 from employees where id = sirh.me()) then raise exception 'Compte non rattaché à un salarié.'; end if;
  perform sirh.ts_clore_auto();
  if exists(select 1 from ts_demandes where emp = sirh.me() and statut <> 'close') then raise exception 'Une demande est déjà en cours de traitement.'; end if;
  insert into ts_demandes(emp, echeance, etape_due) values (sirh.me(), ech, ech) returning id into i;
  perform sirh.ts_step(i, 'Demande envoyée', 'Réponse due avant le ' || to_char(ech, 'DD/MM/YYYY'));
  perform sirh.ts_notif_rh('Demande d''information sur la rémunération de ' || sirh.full_name(sirh.me()) || ', réponse due avant le ' || to_char(ech, 'DD/MM/YYYY') || '.', sirh.me());
  perform sirh.audit('Information salariale demandée', sirh.me(), 'Réponse due avant le ' || to_char(ech, 'DD/MM/YYYY'));
  return i;
end $$;
-- 2. les RH répondent (première réponse, ou réponse à une demande de précisions)
drop function if exists sirh.ts_repondre(bigint);
create or replace function sirh.ts_repondre(d bigint, texte text default null) returns void language plpgsql security definer set search_path = sirh as $$
declare r ts_demandes; due date := (sirh.today() + interval '2 months')::date;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into r from ts_demandes where id = d for update; if r.id is null then raise exception 'Demande introuvable.'; end if;
  if r.emp = sirh.me() then raise exception 'Vous ne pouvez pas traiter votre propre dossier : une autre personne des RH s''en charge.'; end if;
  if r.statut not in ('attente','precisions') then raise exception 'Demande déjà traitée.'; end if;
  if r.statut = 'precisions' and char_length(btrim(coalesce(texte,''))) < 10 then raise exception 'Répondez à la question du salarié (10 caractères au moins).'; end if;
  update ts_demandes set statut = 'repondue', repondu_le = sirh.today(), repondu_par = sirh.me(), reponse = sirh.ts_calc(r.emp), etape_due = due where id = d;
  perform sirh.ts_step(d, case when r.statut = 'precisions' then 'Précisions apportées' else 'Réponse transmise' end, coalesce(btrim(texte),''));
  perform sirh.notify(r.emp, 'ok', 'demande', case when r.statut = 'precisions' then 'Les RH ont répondu à votre demande de précisions sur votre rémunération.' else 'La réponse à votre demande d''information sur votre rémunération est disponible.' end, '#remuneration');
  perform sirh.audit('Information salariale transmise', r.emp, coalesce(btrim(texte),''));
end $$;
-- 3. le salarié clôt, demande des précisions ou conteste un écart
create or replace function sirh.ts_suite(d bigint, choix text, texte text default '') returns void language plpgsql security definer set search_path = sirh as $$
declare r ts_demandes;
begin
  perform sirh.rec_ecrit();
  select * into r from ts_demandes where id = d for update; if r.id is null or r.emp <> sirh.me() then raise exception 'Demande introuvable.'; end if;
  if r.statut <> 'repondue' then raise exception 'Ce dossier n''attend pas de réponse de votre part.'; end if;
  if choix = 'clore' then
    update ts_demandes set statut = 'close', decision = 'clos', clos_le = sirh.today(), etape_due = null where id = d;
    perform sirh.ts_step(d, 'Dossier clos par le salarié', coalesce(btrim(texte),''));
    perform sirh.audit('Information salariale close', r.emp, '');
  elsif choix in ('precisions','contester') then
    if char_length(btrim(coalesce(texte,''))) < 10 then raise exception 'Expliquez votre demande (10 caractères au moins).'; end if;
    if choix = 'precisions' then
      update ts_demandes set statut = 'precisions', question = btrim(texte), etape_due = sirh.today() + 15 where id = d;
      perform sirh.ts_step(d, 'Précisions demandées', btrim(texte));
      perform sirh.ts_notif_rh(sirh.full_name(r.emp) || ' demande des précisions sur sa rémunération, réponse sous 15 jours.', r.emp);
      perform sirh.audit('Précisions salariales demandées', r.emp, '');
    else
      update ts_demandes set statut = 'analyse', contestation = btrim(texte), etape_due = (sirh.today() + interval '1 month')::date where id = d;
      perform sirh.ts_step(d, 'Écart contesté', btrim(texte));
      perform sirh.ts_notif_rh(sirh.full_name(r.emp) || ' conteste un écart de rémunération : analyse à mener sous 1 mois.', r.emp);
      perform sirh.audit('Écart de rémunération contesté', r.emp, '');
    end if;
  else raise exception 'Choix inconnu.'; end if;
end $$;
-- 4. les RH analysent la contestation : écart justifié, ou revalorisation proposée à la direction générale
drop function if exists sirh.ts_analyser(bigint,text,text,numeric);
create or replace function sirh.ts_analyser(d bigint, conclusion text, texte text, montant numeric default null, confirme boolean default false) returns void language plpgsql security definer set search_path = sirh as $$
declare r ts_demandes; sal numeric; dg text := sirh.ts_dg();
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into r from ts_demandes where id = d for update; if r.id is null then raise exception 'Demande introuvable.'; end if;
  if r.emp = sirh.me() then raise exception 'Vous ne pouvez pas traiter votre propre dossier : une autre personne des RH s''en charge.'; end if;
  if r.statut <> 'analyse' then raise exception 'Ce dossier n''est pas en analyse.'; end if;
  if char_length(btrim(coalesce(texte,''))) < 20 then raise exception 'Motivez l''analyse par des critères objectifs (20 caractères au moins).'; end if;
  select salaire into sal from employees_private where id = r.emp;
  if conclusion = 'justifie' then
    update ts_demandes set statut = 'close', decision = 'justifie', constat = btrim(texte), clos_le = sirh.today(), etape_due = null where id = d;
    perform sirh.ts_step(d, 'Écart justifié', btrim(texte));
    perform sirh.notify(r.emp, 'info', 'demande', 'Les RH ont analysé votre contestation : l''écart est justifié par des critères objectifs. Le détail est dans « Ma rémunération ».', '#remuneration');
    perform sirh.audit('Écart de rémunération justifié', r.emp, btrim(texte));
  elsif conclusion = 'revalo' then
    if montant is null or montant <= coalesce(sal,0) then raise exception 'Le salaire proposé doit être supérieur au salaire actuel.'; end if;
    -- la directive interdit de plafonner à l'avance la correction d'un écart : au-delà de 30 %, confirmation et justification détaillée
    if montant > coalesce(sal,0) * 1.3 and not coalesce(confirme, false) then raise exception 'Revalorisation supérieure à 30 %% : confirmez le montant.'; end if;
    if montant > coalesce(sal,0) * 1.3 and char_length(btrim(texte)) < 60 then raise exception 'Revalorisation supérieure à 30 %% : détaillez la justification (60 caractères au moins).'; end if;
    update ts_demandes set statut = 'arbitrage', constat = btrim(texte), propose = montant, etape_due = sirh.today() + 15 where id = d;
    perform sirh.ts_step(d, 'Revalorisation proposée', btrim(texte) || ' · ' || to_char(coalesce(sal,0), 'FM999G999') || ' € → ' || to_char(montant, 'FM999G999') || ' €');
    if dg is not null and dg <> r.emp then perform sirh.notify(dg, 'att', 'demande', 'Revalorisation à arbitrer pour ' || sirh.full_name(r.emp) || ' (transparence salariale), sous 15 jours.', '#transparence');
    -- l'arbitre est lui-même concerné : l'administratrice arbitre à sa place (onglet Arbitrages), les RH sont prévenus
    else perform sirh.ts_notif_rh('Revalorisation proposée pour ' || sirh.full_name(r.emp) || ', arbitre désigné : l''arbitrage revient à l''administratrice.', r.emp); end if;
    perform sirh.audit('Revalorisation salariale proposée', r.emp, to_char(montant, 'FM999G999') || ' €');
  else raise exception 'Conclusion inconnue.'; end if;
end $$;
-- 5. la direction générale valide ou refuse ; 6. le salarié est notifié et le dossier clos
drop function if exists sirh.ts_arbitrer(bigint,boolean,text);
create or replace function sirh.ts_critere(c text) returns text language sql immutable as $$
  select case c when 'competences' then 'Compétences' when 'efforts' then 'Efforts' when 'responsabilites' then 'Responsabilités'
    when 'conditions' then 'Conditions de travail' when 'anciennete' then 'Ancienneté' when 'performance' then 'Performance évaluée' end $$;
create or replace function sirh.ts_arbitrer(d bigint, ok boolean, texte text default '', critere text default null, retro_date date default null, retro_montant numeric default null) returns void language plpgsql security definer set search_path = sirh as $$
declare r ts_demandes; sal numeric; rt text := '';
begin
  perform sirh.rec_ecrit(); if not sirh.ts_arbitre() then raise exception 'Réservé à la direction générale.'; end if;
  select * into r from ts_demandes where id = d for update; if r.id is null then raise exception 'Demande introuvable.'; end if;
  if r.emp = sirh.me() then raise exception 'Vous ne pouvez pas arbitrer votre propre revalorisation : l''administratrice s''en charge.'; end if;
  if r.statut <> 'arbitrage' then raise exception 'Ce dossier n''attend pas d''arbitrage.'; end if;
  select salaire into sal from employees_private where id = r.emp;
  if ok then
    -- régularisation rétroactive (rappel de salaire) : date de départ et montant brut, dans la limite de la prescription de 3 ans
    if retro_date is not null or retro_montant is not null then
      if retro_date is null or retro_montant is null or retro_montant <= 0 then raise exception 'Rappel de salaire : indiquez la date de départ et un montant positif.'; end if;
      if retro_date > sirh.today() then raise exception 'Rappel de salaire : la date de départ doit être passée.'; end if;
      if retro_date < (sirh.today() - interval '3 years')::date then raise exception 'Rappel de salaire : 3 ans au plus (prescription des salaires).'; end if;
      rt := ' · Rappel de salaire : ' || to_char(retro_montant, 'FM999G999') || ' € brut depuis le ' || to_char(retro_date, 'DD/MM/YYYY');
    end if;
    update employees_private set salaire = r.propose where id = r.emp;
    update ts_demandes set statut = 'close', decision = 'revalorise', ancien = sal, clos_le = sirh.today(), etape_due = null,
      retro_date = ts_arbitrer.retro_date, retro_montant = ts_arbitrer.retro_montant where id = d;
    perform sirh.ts_step(d, 'Revalorisation validée', coalesce(btrim(texte),'') || case when coalesce(btrim(texte),'') = '' then '' else ' · ' end || 'Nouveau salaire : ' || to_char(r.propose, 'FM999G999') || ' €, à compter de ce mois' || rt);
    perform sirh.notify(r.emp, 'ok', 'demande', 'Votre salaire est revalorisé à ' || to_char(r.propose, 'FM999G999') || ' € brut annuel, suite à votre demande de transparence salariale' ||
      case when rt = '' then '.' else ', avec un rappel de ' || to_char(ts_arbitrer.retro_montant, 'FM999G999') || ' € brut.' end, '#remuneration');
    perform sirh.audit('Revalorisation salariale validée', r.emp, to_char(coalesce(sal,0), 'FM999G999') || ' € → ' || to_char(r.propose, 'FM999G999') || ' €' || rt);
    perform sirh.ts_notif_rh('Arbitrage rendu sur le dossier de transparence salariale de ' || sirh.full_name(r.emp) || ' : revalorisation validée' || case when rt = '' then '' else ', rappel de salaire à verser en paie' end || '.', r.emp);
  else
    -- un écart reconnu non justifié ne se referme pas sur un simple refus : critère objectif, puis nouvelle analyse des RH
    if sirh.ts_critere(critere) is null then raise exception 'Choisissez le critère objectif qui justifie le refus.'; end if;
    if char_length(btrim(coalesce(texte,''))) < 30 then raise exception 'Expliquez en quoi ce critère justifie l''écart (30 caractères au moins).'; end if;
    update ts_demandes set statut = 'analyse', critere_refus = critere, propose = null, etape_due = (sirh.today() + interval '1 month')::date where id = d;
    perform sirh.ts_step(d, 'Revalorisation refusée par la direction', sirh.ts_critere(critere) || ' · ' || btrim(texte));
    perform sirh.notify(r.emp, 'info', 'demande', 'La direction n''a pas retenu la revalorisation proposée. Les RH réexaminent votre dossier au regard du critère invoqué, sous 1 mois.', '#remuneration');
    perform sirh.audit('Revalorisation salariale refusée', r.emp, sirh.ts_critere(critere) || ' · ' || btrim(texte));
    perform sirh.ts_notif_rh('La direction a refusé la revalorisation de ' || sirh.full_name(r.emp) || ' (critère : ' || lower(sirh.ts_critere(critere)) || ') : nouvelle analyse sous 1 mois.', r.emp);
  end if;
end $$;
grant execute on function sirh.ts_demander(), sirh.ts_repondre(bigint,text), sirh.ts_suite(bigint,text,text), sirh.ts_analyser(bigint,text,text,numeric,boolean), sirh.ts_arbitrer(bigint,boolean,text,text,date,numeric) to authenticated;

-- jeu de démo : un dossier à chaque étape du circuit
create or replace function sirh.ts_seed() returns void language plpgsql security definer set search_path = sirh as $$
declare a text; b text; c text; e text; f text; i bigint; t date := sirh.today();
begin
  -- les revalorisations validées pendant la journée sont annulées : on rend le premier salaire connu
  update employees_private p set salaire = x.ancien from (select distinct on (emp) emp, ancien from ts_demandes where decision = 'revalorise' and ancien is not null order by emp, id) x where x.emp = p.id;
  delete from ts_demandes where true;
  insert into ts_grille(csp, niveau, smin, smax, criteres)
  select e.csp, v.n, floor(min(p.salaire) / 100) * 100, ceil(max(p.salaire) / 100) * 100, v.t
  from employees e join employees_private p on p.id = e.id
  join (values ('Ouvrier', 1, 'Exécution de travaux de fabrication, de logistique ou de maintenance selon des consignes. Critères : technicité du poste, habilitations requises (CACES, SST), conditions de travail et horaires, expérience.'),
               ('Employé', 2, 'Travaux administratifs, commerciaux ou de support, avec autonomie dans le cadre de procédures. Critères : expertise métier, relation avec les clients ou fournisseurs, autonomie, expérience.'),
               ('Agent de maîtrise', 3, 'Encadrement d''une équipe ou expertise technique. Critères : taille de l''équipe encadrée, responsabilité sur la sécurité et la qualité, niveau d''expertise, expérience.'),
               ('Cadre', 4, 'Responsabilité d''un service, d''un projet ou d''une expertise de haut niveau. Critères : périmètre de responsabilité, impact budgétaire, expertise, management.')) v(c, n, t) on v.c = e.csp
  where not e.recrue group by e.csp, v.n, v.t
  on conflict (csp) do update set niveau = excluded.niveau, smin = excluded.smin, smax = excluded.smax, criteres = excluded.criteres, maj = sirh.today(), maj_par = null;
  -- la salariée de démo : dossier clos par elle après la réponse
  insert into ts_demandes(emp, cree, echeance, statut, repondu_le, repondu_par, reponse, decision, clos_le)
    values ('S0172', t - 24, (t - 24 + interval '2 months')::date, 'close', t - 20, 'S0406', sirh.ts_calc('S0172'), 'clos', t - 18) returning id into i;
  insert into ts_etapes(dem, le, acteur, etape, texte) values (i, t - 24, 'S0172', 'Demande envoyée', ''), (i, t - 20, 'S0406', 'Réponse transmise', ''), (i, t - 18, 'S0172', 'Dossier clos par le salarié', '');
  select id into a from employees where csp = 'Employé' and id not in ('S0172','S0575','S0406','S0445') and not recrue order by id limit 1;
  select id into b from employees where csp = 'Ouvrier' and id not in ('S0172','S0575','S0406','S0445') and not recrue order by id offset 3 limit 1;
  select id into c from employees where csp = 'Employé' and sexe = 'F' and id not in ('S0172','S0575','S0406','S0445', a) and not recrue order by id offset 5 limit 1;
  select id into e from employees where csp = 'Agent de maîtrise' and sexe = 'F' and id not in ('S0172','S0575','S0406','S0445') and not recrue order by id offset 2 limit 1;
  select id into f from employees where csp = 'Ouvrier' and id not in ('S0172','S0575','S0406','S0445', b) and not recrue order by id offset 9 limit 1;
  -- deux demandes à instruire
  insert into ts_demandes(emp, cree, echeance, etape_due) values (a, t - 51, (t - 51 + interval '2 months')::date, (t - 51 + interval '2 months')::date) returning id into i;
  insert into ts_etapes(dem, le, acteur, etape) values (i, t - 51, a, 'Demande envoyée');
  insert into ts_demandes(emp, cree, echeance, etape_due) values (b, t - 6, (t - 6 + interval '2 months')::date, (t - 6 + interval '2 months')::date) returning id into i;
  insert into ts_etapes(dem, le, acteur, etape) values (i, t - 6, b, 'Demande envoyée');
  -- une demande de précisions
  insert into ts_demandes(emp, cree, echeance, statut, repondu_le, repondu_par, reponse, question, etape_due)
    values (f, t - 40, (t - 40 + interval '2 months')::date, 'precisions', t - 30, 'S0406', sirh.ts_calc(f), 'Pourquoi mon salaire est-il dans le bas de la fourchette alors que j''ai mon CACES depuis 3 ans ?', t + 5) returning id into i;
  insert into ts_etapes(dem, le, acteur, etape, texte) values (i, t - 40, f, 'Demande envoyée', ''), (i, t - 30, 'S0406', 'Réponse transmise', ''),
    (i, t - 10, f, 'Précisions demandées', 'Pourquoi mon salaire est-il dans le bas de la fourchette alors que j''ai mon CACES depuis 3 ans ?');
  -- une contestation à analyser
  insert into ts_demandes(emp, cree, echeance, statut, repondu_le, repondu_par, reponse, contestation, etape_due)
    values (c, t - 45, (t - 45 + interval '2 months')::date, 'analyse', t - 35, 'S0406', sirh.ts_calc(c), 'Le salaire moyen des hommes de ma catégorie est plus élevé que le mien à poste et ancienneté comparables. Je demande une analyse de mon positionnement.', t + 18) returning id into i;
  insert into ts_etapes(dem, le, acteur, etape, texte) values (i, t - 45, c, 'Demande envoyée', ''), (i, t - 35, 'S0406', 'Réponse transmise', ''),
    (i, t - 12, c, 'Écart contesté', 'Le salaire moyen des hommes de ma catégorie est plus élevé que le mien à poste et ancienneté comparables. Je demande une analyse de mon positionnement.');
  -- une revalorisation à arbitrer par la direction générale
  insert into ts_demandes(emp, cree, echeance, statut, repondu_le, repondu_par, reponse, contestation, constat, propose, etape_due)
    select e, t - 70, (t - 70 + interval '2 months')::date, 'arbitrage', t - 60, 'S0406', sirh.ts_calc(e),
      'Je constate un écart avec mes collègues masculins agents de maîtrise, à responsabilités égales.',
      'Comparée aux agents de maîtrise du même service et d''ancienneté proche, la salariée est en dessous de la médiane alors que son périmètre d''encadrement est équivalent. Écart non justifié par un critère objectif.',
      round(p.salaire * 1.045 / 100) * 100, t + 9
    from employees_private p where p.id = e returning id into i;
  insert into ts_etapes(dem, le, acteur, etape, texte) select i, x.le, x.ac, x.et, x.tx from (values
    (t - 70, e, 'Demande envoyée', ''), (t - 60, 'S0406', 'Réponse transmise', ''),
    (t - 40, e, 'Écart contesté', 'Je constate un écart avec mes collègues masculins agents de maîtrise, à responsabilités égales.'),
    (t - 6, 'S0406', 'Revalorisation proposée', 'Comparée aux agents de maîtrise du même service et d''ancienneté proche, la salariée est en dessous de la médiane alors que son périmètre d''encadrement est équivalent. Écart non justifié par un critère objectif.')) x(le, ac, et, tx);
  -- un dossier resté sans suite, clos automatiquement 2 mois après la réponse
  select id into a from employees where csp = 'Cadre' and id not in ('S0172','S0575','S0406','S0445') and not recrue order by id offset 4 limit 1;
  insert into ts_demandes(emp, cree, echeance, statut, repondu_le, repondu_par, reponse, decision, clos_le)
    values (a, t - 110, (t - 110 + interval '2 months')::date, 'close', t - 95, 'S0406', sirh.ts_calc(a), 'clos_auto', (t - 95 + interval '2 months')::date) returning id into i;
  insert into ts_etapes(dem, le, acteur, etape, texte) values (i, t - 110, a, 'Demande envoyée', ''), (i, t - 95, 'S0406', 'Réponse transmise', ''),
    (i, (t - 95 + interval '2 months')::date, null, 'Dossier clos automatiquement', sirh.ts_recours());
  if to_regclass('sirh.cse_demandes') is not null then perform sirh.cse_seed(); end if;
end $$;
revoke all on function sirh.ts_seed() from public, anon, authenticated;  -- jouée en fin de section 17

-- =====================================================================
-- 17. Arbitrages de Noémie du 17/12 : arbitre et élus du CSE désignés, clôture automatique,
--     demandes d'information du CSE, candidatures de la direction, recettes privées, journal d'audit 1 an
-- =====================================================================
-- rôles désignés par l'administratrice (clé « roles » du paramétrage, remise à zéro chaque nuit comme le reste)
-- (def_roles, roles_cfg et is_cse : avant la section 15)
create or replace function sirh.check_roles(nv jsonb, ov jsonb) returns void language plpgsql security definer set search_path = sirh as $$
declare o jsonb; n jsonb;
begin
  if not sirh.has_role('admin') or sirh.view_as() is not null then raise exception 'Réservé à l''administratrice.'; end if;
  if jsonb_typeof(nv) <> 'object' or exists(select 1 from jsonb_object_keys(nv) j where j not in ('arbitre','cse')) then raise exception 'Rôle inconnu.'; end if;
  if jsonb_typeof(nv->'arbitre') = 'string' and not exists(select 1 from employees where id = nv->>'arbitre' and not recrue) then raise exception 'Arbitre : salarié introuvable.'; end if;
  if nv ? 'arbitre' and jsonb_typeof(nv->'arbitre') not in ('string','null') then raise exception 'Arbitre : salarié introuvable.'; end if;
  if nv ? 'cse' and (jsonb_typeof(nv->'cse') <> 'array' or jsonb_array_length(nv->'cse') > 12
     or exists(select 1 from jsonb_array_elements(nv->'cse') x where jsonb_typeof(x) <> 'string' or not exists(select 1 from employees where id = x #>> '{}')))
    then raise exception 'Élus du CSE : salarié introuvable.'; end if;
  o := sirh.def_roles() || coalesce(ov, '{}'::jsonb); n := sirh.def_roles() || nv;
  if o->'arbitre' is distinct from n->'arbitre' then
    perform sirh.audit('Arbitre des revalorisations désigné', coalesce(n->>'arbitre',''),
      coalesce(sirh.full_name(o->>'arbitre'), 'automatique') || ' → ' || coalesce(sirh.full_name(n->>'arbitre'), 'automatique (premier salarié sans manager)')); end if;
  if o->'cse' is distinct from n->'cse' then
    perform sirh.audit('Élus du CSE modifiés', '', coalesce((select string_agg(sirh.full_name(x), ', ') from jsonb_array_elements_text(n->'cse') x), 'aucun')); end if;
end $$;
revoke all on function sirh.check_roles(jsonb,jsonb) from public, anon, authenticated;

-- clôture automatique d'un dossier resté sans suite 2 mois après la réponse des RH, avec rappel des recours
create or replace function sirh.ts_recours() returns text language sql immutable as $$
  select 'Sans suite du salarié 2 mois après la réponse des RH. Il peut refaire une demande à tout moment, et s''adresser à ses représentants du personnel (CSE), à l''inspection du travail ou au Défenseur des droits.'::text $$;
create or replace function sirh.ts_clore_auto() returns int language plpgsql security definer set search_path = sirh as $$
declare r record; n int := 0;
begin
  for r in select id, emp from ts_demandes where statut = 'repondue' and repondu_le is not null and (repondu_le + interval '2 months')::date <= sirh.today() for update loop
    update ts_demandes set statut = 'close', decision = 'clos_auto', clos_le = sirh.today(), etape_due = null where id = r.id;
    insert into ts_etapes(dem, acteur, etape, texte) values (r.id, null, 'Dossier clos automatiquement', sirh.ts_recours());
    perform sirh.notify(r.emp, 'info', 'demande', 'Votre dossier de transparence salariale est clos, faute de suite 2 mois après la réponse des RH. Vous pouvez refaire une demande à tout moment.', '#remuneration');
    perform sirh.audit('Information salariale close automatiquement', r.emp, '');
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function sirh.ts_clore_auto() from public, anon; grant execute on function sirh.ts_clore_auto() to authenticated;

-- demandes d'information des élus du CSE aux RH (chiffres globaux, jamais de salaire individuel)
create table if not exists sirh.cse_demandes(id bigint generated by default as identity primary key,
  emp text not null references sirh.employees(id) on delete cascade, le date not null default sirh.today(),
  objet text not null check (char_length(objet) between 5 and 120), texte text not null check (char_length(texte) <= 1200),
  echeance date not null, statut text not null default 'attente' check (statut in ('attente','repondue')),
  reponse text, repondu_le date, repondu_par text);
alter table sirh.cse_demandes enable row level security;
drop policy if exists cd_read on sirh.cse_demandes;
create policy cd_read on sirh.cse_demandes for select to authenticated using (sirh.is_staff() or sirh.is_cse());
revoke all on sirh.cse_demandes from anon, authenticated; grant select on sirh.cse_demandes to authenticated; grant all on sirh.cse_demandes to service_role;
create or replace function sirh.cse_demander(objet text, texte text) returns bigint language plpgsql security definer set search_path = sirh as $$
declare i bigint; ech date := (sirh.today() + interval '1 month')::date;
begin
  perform sirh.rec_ecrit(); if not sirh.is_cse() then raise exception 'Réservé aux élus du CSE.'; end if;
  if char_length(btrim(coalesce(objet,''))) < 5 then raise exception 'Indiquez l''objet de la demande (5 caractères au moins).'; end if;
  if char_length(btrim(coalesce(texte,''))) < 20 then raise exception 'Précisez votre demande (20 caractères au moins).'; end if;
  insert into cse_demandes(emp, objet, texte, echeance) values (sirh.me(), left(btrim(objet), 120), left(btrim(texte), 1200), ech) returning id into i;
  perform sirh.ts_notif_rh('Demande d''information du CSE (' || sirh.full_name(sirh.me()) || ') : ' || left(btrim(objet), 80) || ', réponse avant le ' || to_char(ech, 'DD/MM/YYYY') || '.', sirh.me());
  perform sirh.audit('Demande d''information du CSE', sirh.me(), left(btrim(objet), 120));
  return i;
end $$;
drop function if exists sirh.cse_repondre(bigint,text);
create or replace function sirh.cse_repondre(d bigint, txt text) returns void language plpgsql security definer set search_path = sirh as $$
declare r cse_demandes;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into r from cse_demandes where id = d for update; if r.id is null then raise exception 'Demande introuvable.'; end if;
  if r.statut <> 'attente' then raise exception 'Demande déjà traitée.'; end if;
  if r.emp = sirh.me() then raise exception 'Vous ne pouvez pas répondre à votre propre demande : une autre personne des RH s''en charge.'; end if;
  if char_length(btrim(coalesce(txt,''))) < 20 then raise exception 'Rédigez la réponse (20 caractères au moins).'; end if;
  update cse_demandes set statut = 'repondue', reponse = left(btrim(txt), 1200), repondu_le = sirh.today(), repondu_par = sirh.me() where id = d;
  perform sirh.notify(r.emp, 'ok', 'demande', 'Les RH ont répondu à la demande d''information du CSE : « ' || r.objet || ' ».', '#transparence');
  perform sirh.audit('Réponse au CSE', r.emp, r.objet);
end $$;
revoke all on function sirh.cse_demander(text,text), sirh.cse_repondre(bigint,text) from public, anon;
grant execute on function sirh.cse_demander(text,text), sirh.cse_repondre(bigint,text) to authenticated;
create or replace function sirh.cse_seed() returns void language plpgsql security definer set search_path = sirh as $$
declare t date := sirh.today();
begin
  delete from cse_demandes where true;
  insert into cse_demandes(emp, le, objet, texte, echeance, statut, reponse, repondu_le, repondu_par) values
    ('S0172', t - 34, 'Écarts de rémunération par catégorie', 'Le CSE souhaite connaître l''écart de rémunération entre les femmes et les hommes dans chaque catégorie, et les catégories où il dépasse 5 %.', t - 4, 'repondue',
     'Le rapport des écarts est désormais consultable par les élus dans « Transparence salariale ». Une catégorie dépasse 5 % : les agents de maîtrise. Une analyse est en cours et un point sera fait à la prochaine réunion du CSE.', t - 27, 'S0406'),
    ('S0172', t - 3, 'Mesures de correction chez les agents de maîtrise', 'Quelles mesures sont prévues pour corriger l''écart constaté chez les agents de maîtrise, et dans quel délai ?', (t - 3 + interval '1 month')::date, 'attente', null, null, null);
end $$;
revoke all on function sirh.cse_seed() from public, anon, authenticated;

-- recrutement : la direction ne voit que les candidats en offre ou embauchés, et jamais leur e-mail
drop policy if exists ca_read on sirh.candidats;
create policy ca_read on sirh.candidats for select to authenticated using (sirh.is_staff()
  or (sirh.has_role('direction') and etape in ('offre','embauche'))
  or (etape <> 'recu' and exists(select 1 from sirh.postes p where p.id = poste and p.manager = sirh.me())));
revoke select on sirh.candidats from authenticated;
grant select (id, poste, prenom, nom, source, etape, recu, maj, refus_le, motif_refus, note, avis, avis_par, hist, emp, arrivee, anonyme) on sirh.candidats to authenticated;
-- e-mails : RH, et manager du poste à partir de la présélection
create or replace function sirh.rec_emails() returns table(id bigint, email text) language sql stable security definer set search_path = sirh as $$
  select c.id, c.email from candidats c where sirh.is_staff()
    or (c.etape <> 'recu' and exists(select 1 from postes p where p.id = c.poste and p.manager = sirh.me())) $$;
revoke all on function sirh.rec_emails() from public, anon; grant execute on function sirh.rec_emails() to authenticated;

-- recettes : historique des campagnes, lisible par l'administratrice seulement (plus de fichier public)
create table if not exists sirh.recettes(id text primary key, ts timestamptz not null default now(), data jsonb not null);
alter table sirh.recettes enable row level security;
drop policy if exists rc_read on sirh.recettes;
create policy rc_read on sirh.recettes for select to authenticated using (sirh.has_role('admin'));
revoke all on sirh.recettes from anon, authenticated; grant select on sirh.recettes to authenticated; grant all on sirh.recettes to service_role;

-- journal d'audit : conservé 1 an glissant, purgé chaque nuit par la remise à zéro
create or replace function sirh.audit_purge() returns int language plpgsql security definer set search_path = sirh as $$
declare n int;
begin
  delete from audit_log where ts < to_char((now() at time zone 'Europe/Paris') - interval '1 year', 'YYYY-MM-DD"T"HH24:MI');
  get diagnostics n = row_count; return n;
end $$;
revoke all on function sirh.audit_purge() from public, anon, authenticated; grant execute on function sirh.audit_purge() to service_role;

-- jeu de démo de la transparence (dossiers et demandes du CSE), une fois toutes les fonctions en place
select sirh.ts_seed();
notify pgrst, 'reload schema';

-- =====================================================================
-- 18. Centres de coûts : référentiel, rattachement daté des salariés (répartition possible),
--     réorganisations datées (passées ou planifiées) et masse salariale par centre au prorata des dates
-- =====================================================================
create table if not exists sirh.centres_couts(code text primary key check (code ~ '^CC-[A-Z0-9-]{2,20}$'),
  libelle text not null check (char_length(libelle) between 3 and 80), resp text references sirh.employees(id) on delete set null,
  actif boolean not null default true, maj date not null default sirh.today(), maj_par text);
alter table sirh.centres_couts enable row level security;
drop policy if exists cc_read on sirh.centres_couts;
create policy cc_read on sirh.centres_couts for select to authenticated using (true);
revoke all on sirh.centres_couts from anon, authenticated; grant select on sirh.centres_couts to authenticated; grant all on sirh.centres_couts to service_role;
-- rattachement du jour : [{"cc":"CC-PROD-L1","p":100}] ; plusieurs lignes pour une fonction partagée, total 100 %
alter table sirh.employees add column if not exists cc jsonb not null default '[]'::jsonb;
-- historique : chaque rattachement vaut à partir de « debut » jusqu'au suivant ; « lot » regroupe une réorganisation
create table if not exists sirh.cc_periodes(id bigint generated by default as identity primary key,
  emp text not null references sirh.employees(id) on delete cascade, debut date not null, rep jsonb not null,
  lot text, lib text, cree timestamptz not null default now(), par text, unique(emp, debut));
alter table sirh.cc_periodes enable row level security;
drop policy if exists ccp_read on sirh.cc_periodes;
create policy ccp_read on sirh.cc_periodes for select to authenticated using (sirh.is_staff() or sirh.has_role('direction'));
revoke all on sirh.cc_periodes from anon, authenticated; grant select on sirh.cc_periodes to authenticated; grant all on sirh.cc_periodes to service_role;

-- « de Hugo André », « d'Océane Brunet »
create or replace function sirh.de_nom(n text) returns text language sql immutable as $$
  select case when n ~* '^[aeiouyàâéèêëîïôöùûüh]' then 'd''' || n else 'de ' || n end $$;
-- rattachement en vigueur à une date
create or replace function sirh.cc_rep_at(e text, d date) returns jsonb language sql stable security definer set search_path = sirh as $$
  select coalesce((select rep from cc_periodes where emp = e and debut <= d order by debut desc limit 1), (select cc from employees where id = e), '[]'::jsonb) $$;
-- applique les rattachements arrivés à échéance (réorganisations planifiées)
create or replace function sirh.cc_appliquer() returns int language plpgsql security definer set search_path = sirh as $$
declare n int;
begin
  update employees e set cc = p.rep from (select distinct on (emp) emp, rep from cc_periodes where debut <= sirh.today() order by emp, debut desc) p
   where p.emp = e.id and e.cc is distinct from p.rep;
  get diagnostics n = row_count; return n;
end $$;
-- contrôle d'une répartition : 1 à 4 centres ouverts, parts multiples de 5 %, total 100 % ; rendue triée
create or replace function sirh.cc_norm(rep jsonb) returns jsonb language plpgsql stable security definer set search_path = sirh as $$
declare tot numeric; x jsonb;
begin
  if jsonb_typeof(rep) <> 'array' or jsonb_array_length(rep) = 0 or jsonb_array_length(rep) > 4 then raise exception 'Indiquez de 1 à 4 centres de coûts.'; end if;
  for x in select * from jsonb_array_elements(rep) loop
    if not exists(select 1 from centres_couts where code = x->>'cc' and actif) then raise exception 'Centre de coûts inconnu ou fermé : %.', coalesce(x->>'cc','?'); end if;
    if jsonb_typeof(x->'p') <> 'number' or (x->>'p')::numeric <= 0 or mod((x->>'p')::numeric, 5) <> 0 then raise exception 'Chaque part est un multiple de 5 %%, au-dessus de 0.'; end if;
  end loop;
  if (select count(distinct v->>'cc') from jsonb_array_elements(rep) v) <> jsonb_array_length(rep) then raise exception 'Un même centre apparaît deux fois.'; end if;
  select sum((v->>'p')::numeric) into tot from jsonb_array_elements(rep) v;
  if tot <> 100 then raise exception 'La répartition doit faire 100 %% (actuellement % %%).', tot; end if;
  return (select jsonb_agg(jsonb_build_object('cc', v->>'cc', 'p', (v->>'p')::numeric) order by (v->>'p')::numeric desc, v->>'cc') from jsonb_array_elements(rep) v);
end $$;
create or replace function sirh.cc_date_ok(d date) returns void language plpgsql stable as $$
begin
  if d < date_trunc('year', sirh.today())::date then raise exception 'La date d''effet ne peut pas précéder le 1er janvier de l''année en cours.'; end if;
  if d > (sirh.today() + interval '1 year')::date then raise exception 'La date d''effet ne peut pas dépasser un an.'; end if;
end $$;

create or replace function sirh.cc_maj(code text, libelle text, resp text default null, actif boolean default true) returns void language plpgsql security definer set search_path = sirh as $$
declare o centres_couts;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  code := upper(btrim(coalesce(code,'')));
  if code !~ '^CC-[A-Z0-9-]{2,20}$' then raise exception 'Code invalide : « CC- » suivi de 2 à 20 lettres, chiffres ou tirets (ex. CC-LOG-VAL).'; end if;
  if char_length(btrim(coalesce(libelle,''))) < 3 then raise exception 'Indiquez le libellé (3 caractères au moins).'; end if;
  if resp is not null and resp <> '' and not exists(select 1 from employees where id = resp) then raise exception 'Responsable introuvable.'; end if;
  select * into o from centres_couts c where c.code = cc_maj.code;
  if not coalesce(actif, true) and exists(select 1 from cc_periodes p where (p.debut >= sirh.today() or p.rep = sirh.cc_rep_at(p.emp, sirh.today()))
      and p.rep @> jsonb_build_array(jsonb_build_object('cc', cc_maj.code)) and exists(select 1 from employees e where e.id = p.emp and not e.recrue)) then
    raise exception 'Des salariés sont rattachés à ce centre, aujourd''hui ou dans une réorganisation planifiée : réaffectez-les avant de le fermer.'; end if;
  insert into centres_couts(code, libelle, resp, actif, maj, maj_par) values (code, btrim(libelle), nullif(resp,''), coalesce(actif,true), sirh.today(), sirh.me())
  on conflict on constraint centres_couts_pkey do update set libelle = excluded.libelle, resp = excluded.resp, actif = excluded.actif, maj = excluded.maj, maj_par = excluded.maj_par;
  perform sirh.audit(case when o.code is null then 'Centre de coûts créé' else 'Centre de coûts modifié' end, '', code || ' · ' || btrim(libelle) || case when coalesce(actif,true) then '' else ' (fermé)' end);
end $$;

-- rattachement d'un salarié à une date d'effet (aujourd'hui par défaut, passée dans l'année ou planifiée jusqu'à un an)
drop function if exists sirh.cc_affecter(text,jsonb);
create or replace function sirh.cc_affecter(e text, rep jsonb, debut date default null) returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_column
declare d date := coalesce(debut, sirh.today()); r jsonb;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if not exists(select 1 from employees where id = e) then raise exception 'Salarié introuvable.'; end if;
  perform sirh.cc_date_ok(d); r := sirh.cc_norm(rep);
  insert into cc_periodes(emp, debut, rep, par) values (e, d, r, sirh.me()) on conflict (emp, debut) do update set rep = excluded.rep, lot = null, lib = null, par = excluded.par, cree = now();
  perform sirh.cc_appliquer();
  perform sirh.audit('Centre de coûts affecté', e, (select string_agg((v->>'cc') || ' ' || (v->>'p') || ' %', ' + ') from jsonb_array_elements(r) v) || ', à compter du ' || to_char(d, 'DD/MM/YYYY'));
end $$;

-- réorganisation : déplacer la part d'un centre vers un autre, pour tout le centre ou l'équipe d'un manager, à une date d'effet
create or replace function sirh.cc_reorg_do(src text, dst text, d date, mgr text, lot text, par text) returns int language plpgsql security definer set search_path = sirh as $$
declare e record; r jsonb; n int := 0; lb text := src || ' → ' || dst || case when mgr is null then '' else ' (équipe ' || sirh.de_nom(sirh.full_name(mgr)) || ')' end;
begin
  for e in select id from employees where not recrue and (mgr is null or manager = mgr) and sirh.cc_rep_at(id, d) @> jsonb_build_array(jsonb_build_object('cc', src)) order by id loop
    select jsonb_agg(jsonb_build_object('cc', c, 'p', p) order by p desc, c) into r from (
      select case when v->>'cc' = src then dst else v->>'cc' end c, sum((v->>'p')::numeric) p from jsonb_array_elements(sirh.cc_rep_at(e.id, d)) v group by 1) z;
    insert into cc_periodes(emp, debut, rep, lot, lib, par) values (e.id, d, r, lot, lb, par)
      on conflict (emp, debut) do update set rep = excluded.rep, lot = excluded.lot, lib = excluded.lib, par = excluded.par, cree = now();
    n := n + 1;
  end loop;
  return n;
end $$;
create or replace function sirh.cc_reorg(src text, dst text, debut date, mgr text default null) returns int language plpgsql security definer set search_path = sirh as $$
declare n int;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if not exists(select 1 from centres_couts where code = src) then raise exception 'Centre de départ inconnu.'; end if;
  if not exists(select 1 from centres_couts where code = dst and actif) then raise exception 'Centre d''arrivée inconnu ou fermé.'; end if;
  if src = dst then raise exception 'Choisissez deux centres différents.'; end if;
  if debut is null then raise exception 'Indiquez la date d''effet.'; end if;
  perform sirh.cc_date_ok(debut);
  if mgr is not null and mgr <> '' and not exists(select 1 from employees where manager = mgr) then raise exception 'Équipe introuvable.'; end if;
  n := sirh.cc_reorg_do(src, dst, debut, nullif(mgr,''), 'R' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSMS'), sirh.me());
  if n = 0 then raise exception 'Aucun salarié rattaché à % à cette date%.', src, case when coalesce(mgr,'') = '' then '' else ' dans cette équipe' end; end if;
  perform sirh.cc_appliquer();
  perform sirh.audit(case when debut > sirh.today() then 'Réorganisation planifiée' else 'Réorganisation des centres de coûts' end, '',
    n || ' salarié' || case when n > 1 then 's' else '' end || ' : ' || src || ' → ' || dst || case when coalesce(mgr,'') = '' then '' else ' (équipe ' || sirh.de_nom(sirh.full_name(mgr)) || ')' end || ', à compter du ' || to_char(debut, 'DD/MM/YYYY'));
  return n;
end $$;
-- annuler une réorganisation planifiée (pas encore en vigueur)
create or replace function sirh.cc_annuler(l text) returns int language plpgsql security definer set search_path = sirh as $$
declare n int; d date; lb text;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select min(debut), min(lib) into d, lb from cc_periodes where lot = l; if d is null then raise exception 'Réorganisation introuvable.'; end if;
  if d <= sirh.today() then raise exception 'Cette réorganisation est déjà en vigueur : faites une nouvelle réorganisation pour revenir en arrière.'; end if;
  delete from cc_periodes where lot = l; get diagnostics n = row_count;
  perform sirh.audit('Réorganisation annulée', '', lb || ', prévue le ' || to_char(d, 'DD/MM/YYYY'));
  return n;
end $$;

-- masse salariale par centre (RH, administratrice, direction), sur l'année en cours au prorata des dates de rattachement ;
-- effectif et ETP au jour ; pour la direction, montants masqués sous 3 personnes
drop function if exists sirh.cc_masse();
create or replace function sirh.cc_masse() returns jsonb language plpgsql security definer set search_path = sirh as $$
declare staff boolean := sirh.is_staff(); y int := extract(year from sirh.today()); a0 date; a1 date;
begin
  if not (staff or sirh.has_role('direction')) then raise exception 'Réservé aux RH et à la direction.'; end if;
  perform sirh.cc_appliquer(); a0 := make_date(y, 1, 1); a1 := make_date(y, 12, 31);
  return (with per as (
      select p.emp, p.rep, greatest(p.debut, a0) a, least(coalesce(lead(p.debut) over (partition by p.emp order by p.debut) - 1, a1), a1) b
      from cc_periodes p join employees e on e.id = p.emp where not e.recrue),
    m as (select per.emp, v->>'cc' cc, (v->>'p')::numeric / 100 * (per.b - per.a + 1) / (a1 - a0 + 1)::numeric w
      from per cross join lateral jsonb_array_elements(per.rep) v where per.b >= per.a),
    br as (select m.cc, round(sum(m.w * coalesce(pr.salaire,0))) brut from m left join employees_private pr on pr.id = m.emp group by m.cc),
    hx as (select v->>'cc' cc, round(sum((v->>'p')::numeric / 100 * hs.h), 1) hsh, round(sum((v->>'p')::numeric / 100 * hs.h * coalesce(pr.salaire,0) / 1607 * 1.25)) hs
      from heures_sup hs join employees e on e.id = hs.emp and not e.recrue left join employees_private pr on pr.id = hs.emp
      cross join lateral jsonb_array_elements(sirh.cc_rep_at(hs.emp, hs.date)) v where hs.statut = 'Validée' and extract(year from hs.date) = y group by 1),
    cu as (select v->>'cc' cc, count(distinct e.id) n, round(sum((v->>'p')::numeric / 100 * case when e.temps = 'Temps partiel' then .8 else 1 end), 1) etp
      from employees e cross join lateral jsonb_array_elements(e.cc) v where not e.recrue group by 1),
    g as (select c.code, coalesce(cu.n,0) n, coalesce(cu.etp,0) etp, coalesce(br.brut,0) brut, coalesce(hx.hs,0) hs, coalesce(hx.hsh,0) hsh
      from centres_couts c left join cu on cu.cc = c.code left join br on br.cc = c.code left join hx on hx.cc = c.code)
    select jsonb_build_object('annee', y, 'taux_charges', 45, 'centres', coalesce(jsonb_agg(jsonb_build_object('code', c.code, 'libelle', c.libelle, 'resp', c.resp, 'actif', c.actif,
      'n', g.n, 'etp', g.etp, 'masque', not staff and g.n between 1 and 2,
      'brut', case when staff or g.n >= 3 or g.n = 0 then g.brut end,
      'charge', case when staff or g.n >= 3 or g.n = 0 then round(g.brut * 1.45) end,
      'hs', case when staff or g.n >= 3 or g.n = 0 then g.hs end, 'hsh', g.hsh) order by c.code), '[]'::jsonb))
    from centres_couts c join g on g.code = c.code);
end $$;
revoke all on function sirh.cc_maj(text,text,text,boolean), sirh.cc_affecter(text,jsonb,date), sirh.cc_masse(), sirh.cc_reorg(text,text,date,text), sirh.cc_annuler(text) from public, anon;
grant execute on function sirh.cc_maj(text,text,text,boolean), sirh.cc_affecter(text,jsonb,date), sirh.cc_masse(), sirh.cc_reorg(text,text,date,text), sirh.cc_annuler(text) to authenticated;
revoke all on function sirh.cc_rep_at(text,date), sirh.cc_appliquer(), sirh.cc_norm(jsonb), sirh.cc_reorg_do(text,text,date,text,text,text) from public, anon, authenticated;

-- jeu de démo : 13 centres ; rattachement de départ au 1er janvier 2020 ; une réorganisation passée (il y a 3 mois)
-- et une planifiée (dans 2 mois), quelques fonctions partagées
create or replace function sirh.cc_seed() returns void language plpgsql security definer set search_path = sirh as $$
declare t date := sirh.today(); m1 text; m2 text;
begin
  delete from cc_periodes where true; delete from centres_couts where true;
  insert into centres_couts(code, libelle, resp) values
    ('CC-DIR','Direction générale',null),('CC-FIN','Finance et contrôle de gestion',null),('CC-RH','Ressources humaines',null),('CC-IT','Systèmes d''information',null),
    ('CC-MKT','Marketing',null),('CC-COM-LYON','Commercial Lyon',null),('CC-RD','Recherche et développement',null),('CC-LOG-VAL','Logistique Valence',null),
    ('CC-LOG-SAV','Logistique, retours et SAV',null),('CC-PROD-L1','Production Saint-Étienne, ligne 1',null),('CC-PROD-L2','Production Saint-Étienne, ligne 2',null),
    ('CC-QUAL','Qualité',null),('CC-SG','Services généraux',null);
  update employees e set cc = jsonb_build_array(jsonb_build_object('cc', case e.dept when 'Direction' then 'CC-DIR' when 'Finance' then 'CC-FIN' when 'RH' then 'CC-RH'
    when 'IT' then 'CC-IT' when 'Marketing' then 'CC-MKT' when 'Commercial' then 'CC-COM-LYON' when 'R&D' then 'CC-RD' when 'Logistique' then 'CC-LOG-VAL'
    when 'Qualité' then 'CC-QUAL' when 'Production' then case when (select count(*) from employees z where z.dept = 'Production' and z.id < e.id) % 2 = 0 then 'CC-PROD-L1' else 'CC-PROD-L2' end else 'CC-SG' end, 'p', 100)) where true;
  -- fonctions partagées : qualité sur les deux lignes, une partie de l'IT au service de la R&D, deux postes RH aux services généraux
  update employees set cc = '[{"cc":"CC-QUAL","p":50},{"cc":"CC-PROD-L1","p":25},{"cc":"CC-PROD-L2","p":25}]'::jsonb where id in (select id from employees where dept = 'Qualité' order by id limit 4);
  update employees set cc = '[{"cc":"CC-IT","p":70},{"cc":"CC-RD","p":30}]'::jsonb where id in (select id from employees where dept = 'IT' order by id offset 2 limit 5);
  update employees set cc = '[{"cc":"CC-RH","p":60},{"cc":"CC-SG","p":40}]'::jsonb where id in (select id from employees where dept = 'RH' and id <> 'S0406' order by id desc limit 2);
  insert into cc_periodes(emp, debut, rep, par) select id, date '2020-01-01', cc, null from employees where not recrue;
  -- réorganisation passée : l'équipe d'un responsable logistique passe aux retours et au SAV
  select e.manager into m1 from employees e where e.dept = 'Logistique' and e.manager is not null and not e.recrue group by e.manager having count(*) between 5 and 12 order by e.manager limit 1;
  if m1 is not null then perform sirh.cc_reorg_do('CC-LOG-VAL', 'CC-LOG-SAV', (date_trunc('month', t) - interval '3 months')::date, m1, 'R-DEMO-1', 'S0406'); end if;
  -- réorganisation planifiée : une équipe de la ligne 2 rejoint la ligne 1
  select e.manager into m2 from employees e where e.cc @> '[{"cc":"CC-PROD-L2"}]' and e.manager is not null and not e.recrue group by e.manager having count(*) between 3 and 12 order by e.manager limit 1;
  if m2 is not null then perform sirh.cc_reorg_do('CC-PROD-L2', 'CC-PROD-L1', (date_trunc('month', t) + interval '2 months')::date, m2, 'R-DEMO-2', 'S0406'); end if;
  perform sirh.cc_appliquer();
  -- responsable budgétaire : le manager le plus ancien rattaché au centre
  update centres_couts c set resp = (select e.id from employees e where e.cc->0->>'cc' = c.code and exists(select 1 from employees s where s.manager = e.id) order by e.entree, e.id limit 1) where true;
  update centres_couts set resp = (select id from employees where manager is null and not recrue order by id limit 1) where code = 'CC-DIR';
  update centres_couts set resp = (select resp from centres_couts where code = 'CC-RH') where code = 'CC-SG';
  update centres_couts set resp = coalesce(m1, resp) where code = 'CC-LOG-SAV';
end $$;
revoke all on function sirh.cc_seed() from public, anon, authenticated;
select sirh.cc_seed();
notify pgrst, 'reload schema';

-- =====================================================================
-- 19. Arrivées et départs : parcours d'intégration et de sortie, tâches datées par responsable,
--     règles légales (DPAE, visite médicale, période d'essai et prévenance, préavis, rupture conventionnelle, licenciement)
-- =====================================================================
-- modèles de parcours : une liste de tâches ; chaque tâche vaut pour une date de référence (ref) décalée de j jours,
-- sous conditions (si : service, CSP, contrat, motif de départ), avec ses prérequis (apres) et une action particulière (act)
create table if not exists sirh.parc_modeles(code text primary key check (code in ('ARR','DEP')), libelle text not null, taches jsonb not null,
  maj date not null default sirh.today(), maj_par text);
create table if not exists sirh.parcours(id bigint generated by default as identity primary key,
  emp text not null references sirh.employees(id) on delete cascade, type text not null check (type in ('arrivee','depart')),
  motif text check (motif in ('demission','rupture','licenciement','retraite','fin_cdd','fin_essai')),
  dates jsonb not null, statut text not null default 'en_cours' check (statut in ('en_cours','termine','annule')),
  parrain text references sirh.employees(id) on delete set null, infos jsonb not null default '{}'::jsonb,
  cree date not null default sirh.today(), par text, clos date, motif_annul text not null default '');
create table if not exists sirh.parc_taches(id bigint generated by default as identity primary key,
  parcours bigint not null references sirh.parcours(id) on delete cascade, k text not null, t text not null, aide text not null default '',
  qui text not null check (qui in ('rh','paie','manager','it','sg','salarie','parrain')), resp text references sirh.employees(id) on delete set null,
  ref text not null, j int not null, echeance date not null, ordre int not null, apres text[] not null default '{}', oblig boolean not null default false, act text,
  statut text not null default 'a_faire' check (statut in ('a_faire','fait','na')), fait_le date, fait_par text, comm text not null default '',
  unique(parcours, k));
create index if not exists parc_taches_p on sirh.parc_taches(parcours);
create index if not exists parc_taches_r on sirh.parc_taches(resp) where statut = 'a_faire';
-- réponses aux questionnaires (rapport d'étonnement, entretien de sortie)
create table if not exists sirh.parc_reponses(tache bigint primary key references sirh.parc_taches(id) on delete cascade,
  kind text not null check (kind in ('etonnement','sortie')), rep jsonb not null, par text, le date not null default sirh.today());

-- paramètres : référents (RH, paie, informatique, services généraux), préavis de démission et durée de la période d'essai par CSP
create or replace function sirh.parc_cfg() returns jsonb language sql stable security definer set search_path = sirh as $$
  select '{"rh":"S0406","paie":"S0408","it":"S0424","sg":"S0409","preavis":{"Ouvrier":1,"Employé":1,"Agent de maîtrise":2,"Cadre":3},"essai":{"Ouvrier":2,"Employé":2,"Agent de maîtrise":3,"Cadre":4}}'::jsonb
    || coalesce((select v from settings where k = 'parcours'), '{}'::jsonb) $$;
-- ajoute n jours ouvrables (du lundi au samedi, hors jours fériés)
create or replace function sirh.ouvrables_add(d date, n int) returns date language plpgsql immutable as $$
declare x date := d; k int := 0;
begin
  while k < n loop x := x + 1; if extract(isodow from x) < 7 and not sirh.is_holiday(x, false) then k := k + 1; end if; end loop;
  return x;
end $$;
-- prévenance due par l'employeur qui rompt la période d'essai, selon le temps de présence (art. L1221-25)
create or replace function sirh.prevenance(entree date, d date) returns int language sql immutable as $$
  select case when d - entree < 8 then 1 when d < entree + interval '1 month' then 2 when d < entree + interval '3 months' then 14 else 30 end $$;
-- préavis légal de licenciement ou de départ à la retraite, en mois, selon l'ancienneté (art. L1234-1)
create or replace function sirh.preavis_legal(entree date, d date) returns int language sql immutable as $$
  select case when d < entree + interval '6 months' then 0 when d < entree + interval '2 years' then 1 else 2 end $$;

alter table sirh.parc_modeles enable row level security; alter table sirh.parcours enable row level security;
alter table sirh.parc_taches enable row level security; alter table sirh.parc_reponses enable row level security;
-- qui voit un parcours : les RH ; le manager (et ses délégués) ; le parrain ; les responsables d'une tâche ; l'arrivant pour son arrivée
create or replace function sirh.parc_vis(p bigint) returns boolean language sql stable security definer set search_path = sirh as $$
  -- le parcours complet : RH, manager direct, délégués pour une arrivée seulement, l'arrivant lui-même.
  -- Les référents (informatique, paie, services généraux) et le parrain n'ont que leurs tâches, par sirh.parc_mes_taches().
  select sirh.is_staff() or exists(select 1 from parcours x where x.id = p and (
      sirh.mgr_of(x.emp) = sirh.me() or (x.type = 'arrivee' and sirh.me() in (select sirh.deciders(x.emp))) or (x.emp = sirh.me() and x.type = 'arrivee'))) $$;
drop policy if exists pm_read on sirh.parc_modeles; create policy pm_read on sirh.parc_modeles for select to authenticated using (sirh.is_staff());
drop policy if exists pa_read on sirh.parcours; create policy pa_read on sirh.parcours for select to authenticated using (sirh.parc_vis(id));
-- tâches : un départ ne montre au salarié que les tâches qui le concernent
drop policy if exists pt_read on sirh.parc_taches;
create policy pt_read on sirh.parc_taches for select to authenticated using (sirh.is_staff()
  or exists(select 1 from sirh.parcours x where x.id = parcours and (sirh.mgr_of(x.emp) = sirh.me() or (x.type = 'arrivee' and sirh.me() in (select sirh.deciders(x.emp)))
     or (x.emp = sirh.me() and ((x.type = 'arrivee' and qui <> 'manager') or qui = 'salarie')))));
-- les tâches confiées à un référent ou au parrain, avec le strict nécessaire du parcours (salarié, type, date pivot)
create or replace function sirh.parc_mes_taches() returns table(id bigint, parcours bigint, k text, t text, aide text, qui text, resp text, echeance date, ordre int, apres text[], oblig boolean, act text,
  statut text, fait_le date, fait_par text, comm text, emp text, type text, pstatut text, pivot date) language sql stable security definer set search_path = sirh as $$
  select t.id, t.parcours, t.k, t.t, t.aide, t.qui, t.resp, t.echeance, t.ordre, t.apres, t.oblig, t.act, t.statut, t.fait_le, t.fait_par, t.comm, x.emp, x.type, x.statut, (x.dates->>'pivot')::date
  from parc_taches t join parcours x on x.id = t.parcours
  where sirh.me() <> '' and (t.resp = sirh.me() or (t.qui = 'parrain' and x.parrain = sirh.me())) $$;
revoke all on function sirh.parc_mes_taches() from public, anon; grant execute on function sirh.parc_mes_taches() to authenticated;
-- réponses : les RH et l'auteur ; le manager lit le rapport d'étonnement de son équipe, jamais l'entretien de sortie
drop policy if exists pr_read on sirh.parc_reponses;
create policy pr_read on sirh.parc_reponses for select to authenticated using (sirh.is_staff() or par = sirh.me()
  or (kind = 'etonnement' and exists(select 1 from sirh.parc_taches t join sirh.parcours x on x.id = t.parcours where t.id = tache and sirh.me() in (select sirh.deciders(x.emp)))));
revoke all on sirh.parc_modeles, sirh.parcours, sirh.parc_taches, sirh.parc_reponses from anon, authenticated;
grant select on sirh.parc_modeles, sirh.parcours, sirh.parc_taches, sirh.parc_reponses to authenticated;
grant all on sirh.parc_modeles, sirh.parcours, sirh.parc_taches, sirh.parc_reponses to service_role;

-- une tâche s'applique-t-elle à ce salarié et à ce motif ?
create or replace function sirh.parc_si(si jsonb, e sirh.employees, motif text) returns boolean language sql stable as $$
  select si is null or jsonb_typeof(si) <> 'object' or (
        (not si ? 'dept' or si->'dept' ? coalesce(e.dept,''))
    and (not si ? 'csp' or si->'csp' ? coalesce(e.csp,''))
    and (not si ? 'contrat' or si->'contrat' ? coalesce(e.contrat,''))
    and (not si ? 'motif' or si->'motif' ? coalesce(motif,''))) $$;
-- responsable d'une tâche selon son rôle
create or replace function sirh.parc_qui(qui text, e text, parrain text) returns text language sql stable security definer set search_path = sirh as $$
  select case qui when 'manager' then sirh.mgr_of(e) when 'salarie' then e when 'parrain' then parrain else sirh.parc_cfg()->>qui end $$;

-- création d'un parcours à partir du modèle (usage interne)
create or replace function sirh.parc_creer(e text, typ text, mot text, d jsonb, par_ text default null) returns bigint language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_column
declare em employees; m jsonb; x jsonb; i int := 0; pid bigint; jj int; r text;
begin
  select * into em from employees where id = e;
  select taches into m from parc_modeles where code = case when typ = 'arrivee' then 'ARR' else 'DEP' end;
  insert into parcours(emp, type, motif, dates, par) values (e, typ, mot, d, coalesce(par_, sirh.me())) returning id into pid;
  for x in select * from jsonb_array_elements(m) loop
    i := i + 1; r := x->>'ref';
    continue when not sirh.parc_si(x->'si', em, mot) or d->>r is null;
    jj := (x->>'j')::int;
    -- décision de fin de période d'essai : prévenance d'un mois pour une période de plus de 3 mois (cadres), sinon deux semaines
    if x->>'act' = 'essai' then jj := - sirh.prevenance(em.entree, (d->>'essai')::date - 14); end if;
    insert into parc_taches(parcours, k, t, aide, qui, resp, ref, j, echeance, ordre, apres, oblig, act)
    values (pid, x->>'k', x->>'t', coalesce(x->>'aide',''), x->>'qui', sirh.parc_qui(x->>'qui', e, null), r, jj, (d->>r)::date + jj, i,
      coalesce((select array_agg(v) from jsonb_array_elements_text(x->'apres') v), '{}'), coalesce((x->>'oblig')::boolean, false), x->>'act');
  end loop;
  -- un prérequis absent (tâche hors conditions) ne bloque pas
  update parc_taches t set apres = coalesce((select array_agg(a) from unnest(t.apres) a where exists(select 1 from parc_taches z where z.parcours = pid and z.k = a)), '{}') where t.parcours = pid;
  return pid;
end $$;
-- prévient chaque responsable des tâches qu'il peut traiter (prérequis faits), une seule fois par parcours et par personne
create or replace function sirh.parc_prevenir(pid bigint, ks text[] default null) returns void language plpgsql security definer set search_path = sirh as $$
declare r record; p parcours; who text := coalesce(sirh.view_as(), sirh.me());
begin
  if sirh.seeding() then return; end if;
  select * into p from parcours where id = pid;
  for r in select t.resp, count(*) n, min(t.echeance) d, min(t.t) t1 from parc_taches t where t.parcours = pid and t.statut = 'a_faire' and t.resp is not null and t.resp <> who
      and (ks is null or t.k = any(ks)) and not exists(select 1 from unnest(t.apres) a join parc_taches z on z.parcours = pid and z.k = a where z.statut = 'a_faire') group by t.resp loop
    perform sirh.notify(r.resp, 'att', 'echeance', case when p.type = 'arrivee' then 'Arrivée de ' else 'Départ de ' end || sirh.full_name(p.emp) || ' : '
      || case when r.n = 1 then '« ' || r.t1 || ' »' else r.n || ' tâches' end || ' à faire, échéance le ' || sirh.fd(r.d) || '.', '#arrivees');
  end loop;
end $$;

-- dates d'un départ selon le motif ; lève une erreur lisible si une règle n'est pas respectée
create or replace function sirh.parc_dates_depart(e text, mot text, d0 date, fin date, dispense boolean) returns jsonb language plpgsql stable security definer set search_path = sirh as $$
declare em employees; c jsonb := sirh.parc_cfg(); pm int; theo date; ent date; notif date; homol date; ess date; pr int;
begin
  select * into em from employees where id = e; if em.id is null then raise exception 'Salarié introuvable.'; end if;
  if mot is null or mot not in ('demission','rupture','licenciement','retraite','fin_cdd','fin_essai') then raise exception 'Choisissez le motif du départ.'; end if;
  if d0 is null and mot <> 'fin_cdd' then raise exception 'Indiquez la date %.', case mot when 'demission' then 'de réception de la lettre de démission' when 'rupture' then 'de signature de la convention'
    when 'licenciement' then 'de présentation de la convocation' when 'retraite' then 'de la demande de départ' else 'de notification de la rupture' end; end if;
  if d0 is not null and (d0 < sirh.today() - 90 or d0 > sirh.today() + 180) then raise exception 'La date indiquée doit se situer entre 3 mois avant et 6 mois après aujourd''hui.'; end if;
  if mot = 'demission' then
    pm := coalesce((c->'preavis'->>coalesce(em.csp,''))::int, 1); theo := (d0 + make_interval(months => pm))::date - 1;
    if fin is null then fin := theo; end if;
    if fin < d0 then raise exception 'Le dernier jour ne peut pas précéder la réception de la lettre.'; end if;
    if fin < theo and not coalesce(dispense,false) then
      raise exception 'Le préavis de % mois court jusqu''au % : cochez la dispense de préavis (demandée par le salarié et acceptée par l''employeur) pour une date plus proche.', pm, sirh.fd(theo); end if;
    return jsonb_build_object('d0', d0, 'pivot', fin, 'preavis_mois', pm, 'preavis_fin', theo, 'dispense', fin < theo);
  elsif mot = 'rupture' then
    homol := sirh.ouvrables_add(d0 + 16, 15);
    if fin is null then fin := homol + 1; end if;
    if fin <= homol then raise exception 'Avec une signature le %, l''homologation est acquise au plus tôt le % : le contrat peut prendre fin au plus tôt le %.', sirh.fd(d0), sirh.fd(homol), sirh.fd(homol + 1); end if;
    return jsonb_build_object('d0', d0, 'retract', d0 + 15, 'envoi', d0 + 16, 'homol', homol, 'pivot', fin);
  elsif mot = 'licenciement' then
    ent := sirh.ouvrables_add(d0, 6); notif := sirh.ouvrables_add(ent, 3);
    pm := greatest(sirh.preavis_legal(em.entree, notif), case when sirh.preavis_legal(em.entree, notif) > 0 then coalesce((c->'preavis'->>coalesce(em.csp,''))::int, 0) else 0 end);
    theo := case when pm = 0 then notif else (notif + make_interval(months => pm))::date - 1 end;
    if fin is null then fin := theo; end if;
    if fin < notif then raise exception 'Le contrat ne peut pas prendre fin avant la notification du licenciement (au plus tôt le %).', sirh.fd(notif); end if;
    if fin < theo and not coalesce(dispense,false) then raise exception 'Le préavis de % mois court jusqu''au % : cochez la dispense de préavis (le préavis non effectué reste payé) pour une date plus proche.', pm, sirh.fd(theo); end if;
    return jsonb_build_object('d0', d0, 'ent', ent, 'notif', notif, 'pivot', fin, 'preavis_mois', pm, 'preavis_fin', theo, 'dispense', fin < theo);
  elsif mot = 'retraite' then
    pm := sirh.preavis_legal(em.entree, d0); theo := case when pm = 0 then d0 else (d0 + make_interval(months => pm))::date - 1 end;
    if fin is null then fin := theo; end if;
    if fin < theo then raise exception 'Le préavis de départ à la retraite (% mois, comme pour un licenciement) court jusqu''au %.', pm, sirh.fd(theo); end if;
    return jsonb_build_object('d0', d0, 'pivot', fin, 'preavis_mois', pm, 'preavis_fin', theo);
  elsif mot = 'fin_cdd' then
    if coalesce(em.contrat,'') <> 'CDD' then raise exception 'Ce salarié n''est pas en CDD.'; end if;
    if fin is null then raise exception 'Indiquez la date de fin du CDD.'; end if;
    if fin < sirh.today() - 30 then raise exception 'La date de fin du CDD est trop ancienne.'; end if;
    return jsonb_build_object('pivot', fin);
  else
    ess := coalesce((select (dates->>'essai2')::date from parcours where emp = e and type = 'arrivee' and statut <> 'annule' order by id desc limit 1),
                    (select (dates->>'essai')::date from parcours where emp = e and type = 'arrivee' and statut <> 'annule' order by id desc limit 1));
    if ess is null then raise exception 'Aucune période d''essai en cours pour ce salarié.'; end if;
    if d0 > ess then raise exception 'La période d''essai a pris fin le % : elle ne peut plus être rompue.', sirh.fd(ess); end if;
    pr := sirh.prevenance(em.entree, d0); theo := d0 + pr;
    -- la période d'essai ne peut pas être prolongée par la prévenance : le contrat prend fin au terme de l'essai, la prévenance non effectuée est payée
    return jsonb_build_object('d0', d0, 'pivot', least(theo, ess), 'prevenance_j', pr, 'essai', ess, 'prevenance_manquante', greatest(0, theo - ess));
  end if;
end $$;

-- lancement d'un parcours d'arrivée (automatique à l'embauche, ou par les RH pour un salarié déjà saisi)
create or replace function sirh.parc_dates_arrivee(e text) returns jsonb language sql stable security definer set search_path = sirh as $$
  select jsonb_build_object('pivot', x.entree) || case when x.contrat = 'CDI' then jsonb_build_object('essai', (x.entree + make_interval(months => m))::date - 1,
     'mi', x.entree + ((((x.entree + make_interval(months => m))::date - 1) - x.entree) / 2)) else '{}'::jsonb end
  from employees x, lateral (select coalesce((sirh.parc_cfg()->'essai'->>coalesce(x.csp,''))::int, 2) m) z where x.id = e $$;
create or replace function sirh.parc_arrivee(e text) returns bigint language plpgsql security definer set search_path = sirh as $$
declare pid bigint; en date;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select entree into en from employees where id = e; if en is null then raise exception 'Salarié introuvable.'; end if;
  if exists(select 1 from parcours where emp = e and type = 'arrivee' and statut = 'en_cours') then raise exception 'Un parcours d''arrivée est déjà en cours pour ce salarié.'; end if;
  if en < sirh.today() - 60 then raise exception 'Le salarié est arrivé il y a plus de 2 mois : il n''y a plus de parcours d''arrivée à lancer.'; end if;
  pid := sirh.parc_creer(e, 'arrivee', null, sirh.parc_dates_arrivee(e));
  perform sirh.audit('Parcours d''arrivée lancé', e, 'arrivée le ' || to_char(en, 'DD/MM/YYYY'));
  perform sirh.parc_prevenir(pid);
  return pid;
end $$;
-- simulation (sans rien enregistrer) puis déclaration d'un départ
create or replace function sirh.parc_simuler(e text, motif text, d0 date default null, fin date default null, dispense boolean default false) returns jsonb language plpgsql stable security definer set search_path = sirh as $$
begin
  if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  return sirh.parc_dates_depart(e, motif, d0, fin, dispense);
end $$;
create or replace function sirh.parc_depart(e text, motif text, d0 date default null, fin date default null, dispense boolean default false, comm text default '') returns bigint language plpgsql security definer set search_path = sirh as $$
declare d jsonb; pid bigint; em employees;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into em from employees where id = e;
  if em.id is null or em.id in ('ADMIN','RECETTE') then raise exception 'Salarié introuvable.'; end if;
  if exists(select 1 from parcours where emp = e and type = 'depart' and statut = 'en_cours') then raise exception 'Un départ est déjà en cours pour ce salarié.'; end if;
  if motif = 'fin_essai' and not sirh.has_role('rh') and not sirh.has_role('admin') then raise exception 'Réservé aux RH.'; end if;
  d := sirh.parc_dates_depart(e, motif, d0, fin, dispense);
  pid := sirh.parc_creer(e, 'depart', motif, d);
  update parcours set infos = jsonb_build_object('comm', btrim(coalesce(comm,''))) where id = pid;
  perform sirh.audit('Départ déclaré', e, (case motif when 'demission' then 'Démission' when 'rupture' then 'Rupture conventionnelle' when 'licenciement' then 'Licenciement'
    when 'retraite' then 'Départ à la retraite' when 'fin_cdd' then 'Fin de CDD' else 'Rupture de la période d''essai' end) || ' · dernier jour le ' || to_char((d->>'pivot')::date, 'DD/MM/YYYY'));
  perform sirh.parc_prevenir(pid);
  return pid;
end $$;

-- traiter une tâche : faite, non applicable (avec motif) ou rouverte ; actions particulières selon la tâche
create or replace function sirh.parc_maj(tid bigint, st text, note text default '', rep jsonb default '{}'::jsonb) returns jsonb language plpgsql security definer set search_path = sirh as $$
declare x parc_taches; p parcours; em employees; who text := sirh.me(); ok boolean; att text; res jsonb := '{}'::jsonb; n int; mx int; dd jsonb; pid bigint; ess date; e2 date; sal numeric; post bigint;
  ns text := st; cm text := note;
begin
  perform sirh.rec_ecrit();
  select * into x from parc_taches where id = tid for update; if x.id is null then raise exception 'Tâche introuvable.'; end if;
  select * into p from parcours where id = x.parcours for update; select * into em from employees where id = p.emp;
  -- un délégué de congés ne fait que les tâches simples d'une arrivée ; les décisions (essai, parrain, remplacement) et les départs restent au manager direct
  ok := sirh.is_staff() or x.resp = who or (x.qui = 'manager' and (sirh.mgr_of(p.emp) = who or (x.act is null and p.type = 'arrivee' and who in (select sirh.deciders(p.emp)))))
    or (x.qui = 'salarie' and p.emp = who) or (x.qui = 'parrain' and p.parrain = who);
  if x.act in ('essai','parrain','remplacer') and not (sirh.is_staff() or sirh.mgr_of(p.emp) = who) then raise exception 'Cette décision revient au manager direct ou aux RH.'; end if;
  if not ok then raise exception 'Cette tâche est confiée à quelqu''un d''autre.'; end if;
  if p.statut <> 'en_cours' then raise exception 'Ce parcours est clos.'; end if;
  if ns not in ('fait','na','a_faire') then raise exception 'Statut inconnu.'; end if;
  if ns = x.statut then raise exception 'La tâche est déjà dans cet état.'; end if;
  if x.qui = 'parrain' and p.parrain is null then raise exception 'Le parrain n''est pas encore désigné.'; end if;
  if ns = 'a_faire' then
    if x.act is not null then raise exception 'Cette décision est enregistrée : elle ne peut pas être rouverte.'; end if;
    if exists(select 1 from parc_taches z where z.parcours = p.id and x.k = any(z.apres) and z.statut <> 'a_faire') then raise exception 'Une tâche qui en dépend est déjà traitée : elle ne peut pas être rouverte.'; end if;
  end if;
  if ns = 'na' then
    if x.oblig then raise exception 'Cette tâche est obligatoire : elle ne peut pas être déclarée non applicable.'; end if;
    if char_length(btrim(coalesce(cm,''))) < 5 then raise exception 'Expliquez pourquoi la tâche ne s''applique pas (5 caractères au moins).'; end if;
  end if;
  if ns = 'fait' then
    select string_agg('« ' || z.t || ' »', ', ' order by z.ordre) into att from parc_taches z where z.parcours = p.id and z.k = any(x.apres) and z.statut = 'a_faire';
    if att is not null then raise exception 'À faire d''abord : %.', att; end if;
    if x.act = 'parrain' then
      if coalesce(rep->>'emp','') = '' or not exists(select 1 from employees where id = rep->>'emp' and not recrue) then raise exception 'Choisissez le parrain ou la marraine.'; end if;
      if rep->>'emp' in (p.emp, sirh.mgr_of(p.emp)) then raise exception 'Le parrain ne peut être ni l''arrivant ni son manager.'; end if;
      update parcours set parrain = rep->>'emp' where id = p.id;
      update parc_taches set resp = rep->>'emp' where parcours = p.id and qui = 'parrain';
      cm := coalesce(nullif(btrim(cm),''), 'Parrain : ' || sirh.full_name(rep->>'emp'));
      if not sirh.seeding() then perform sirh.notify(rep->>'emp', 'info', 'echeance', 'Vous êtes désigné·e pour parrainer ' || sirh.full_name(p.emp) || ', qui arrive le ' || sirh.fd((p.dates->>'pivot')::date) || '.', '#arrivees'); end if;
    elsif x.act = 'essai' then
      if coalesce(rep->>'d','') not in ('confirme','renouvele','rompu') then raise exception 'Choisissez : confirmer, renouveler ou rompre la période d''essai.'; end if;
      ess := coalesce((p.dates->>'essai2')::date, (p.dates->>'essai')::date);
      if rep->>'d' = 'renouvele' then
        if p.dates ? 'essai2' then raise exception 'La période d''essai ne peut être renouvelée qu''une fois.'; end if;
        if sirh.today() > ess then raise exception 'La période d''essai initiale est terminée : elle ne peut plus être renouvelée.'; end if;
        if not coalesce((rep->>'accord')::boolean, false) then raise exception 'Le renouvellement exige l''accord écrit du salarié, donné avant la fin de la période initiale.'; end if;
        mx := coalesce((sirh.parc_cfg()->'essai'->>coalesce(em.csp,''))::int, 2);
        n := coalesce((rep->>'mois')::int, 0); if n < 1 or n > mx then raise exception 'Durée du renouvellement : de 1 à % mois (la durée totale ne peut pas dépasser % mois).', mx, mx * 2; end if;
        e2 := (em.entree + make_interval(months => mx + n))::date - 1;
        update parcours set dates = dates || jsonb_build_object('essai2', e2) where id = p.id;
        insert into parc_taches(parcours, k, t, aide, qui, resp, ref, j, echeance, ordre, apres, oblig, act)
        values (p.id, x.k || 'b', 'Décision de fin de la période d''essai renouvelée', x.aide, 'manager', x.resp, 'essai2', - sirh.prevenance(em.entree, e2 - 14), e2 - sirh.prevenance(em.entree, e2 - 14), x.ordre, '{}', true, 'essai');
        cm := 'Renouvelée de ' || n || ' mois, jusqu''au ' || sirh.fd(e2) || coalesce(' · ' || nullif(btrim(cm),''), '');
        perform sirh.audit('Période d''essai renouvelée', p.emp, 'jusqu''au ' || to_char(e2, 'DD/MM/YYYY'));
      elsif rep->>'d' = 'confirme' then
        update parcours set infos = infos || '{"essai":"confirme"}' where id = p.id;
        cm := 'Période d''essai confirmée' || coalesce(' · ' || nullif(btrim(cm),''), '');
        perform sirh.audit('Période d''essai confirmée', p.emp, sirh.full_name(p.emp));
        if not sirh.seeding() then perform sirh.notify(p.emp, 'ok', 'echeance', 'Votre période d''essai est confirmée. Bienvenue chez Silvarô !', '#arrivees'); end if;
      else
        if sirh.today() > ess then raise exception 'La période d''essai a pris fin le % : elle ne peut plus être rompue.', sirh.fd(ess); end if;
        if char_length(btrim(coalesce(cm,''))) < 10 then raise exception 'Indiquez en quelques mots le motif de la rupture (10 caractères au moins), pour le dossier.'; end if;
        dd := sirh.parc_dates_depart(p.emp, 'fin_essai', sirh.today(), null, false);
        update parcours set infos = infos || '{"essai":"rompu"}', statut = 'termine', clos = sirh.today() where id = p.id;
        update parc_taches set statut = 'na', comm = 'Période d''essai rompue', fait_le = sirh.today(), fait_par = who where parcours = p.id and statut = 'a_faire' and id <> x.id;
        pid := sirh.parc_creer(p.emp, 'depart', 'fin_essai', dd, who);
        res := jsonb_build_object('depart', pid, 'fin', dd->>'pivot', 'manque', dd->>'prevenance_manquante');
        cm := 'Période d''essai rompue · dernier jour le ' || sirh.fd((dd->>'pivot')::date) || ' · ' || btrim(cm);
        perform sirh.audit('Période d''essai rompue', p.emp, 'dernier jour le ' || to_char((dd->>'pivot')::date, 'DD/MM/YYYY') ||
          case when (dd->>'prevenance_manquante')::int > 0 then ' · prévenance incomplète : ' || (dd->>'prevenance_manquante') || ' j à indemniser' else '' end);
        perform sirh.parc_prevenir(pid);
      end if;
    elsif x.act = 'etonnement' then
      if not (sirh.is_staff() or p.emp = who) then raise exception 'Le rapport d''étonnement est rempli par l''arrivant.'; end if;
      if exists(select 1 from jsonb_each(rep) w where w.key in ('accueil','poste','outils','equipe') and (jsonb_typeof(w.value) <> 'number' or (w.value)::int not between 1 and 5))
         or (select count(*) from jsonb_object_keys(rep) k where k in ('accueil','poste','outils','equipe')) < 4 then raise exception 'Notez chacun des 4 points de 1 à 5.'; end if;
      insert into parc_reponses(tache, kind, rep, par) values (x.id, 'etonnement', jsonb_build_object('accueil', (rep->>'accueil')::int, 'poste', (rep->>'poste')::int, 'outils', (rep->>'outils')::int,
        'equipe', (rep->>'equipe')::int, 'plus', left(btrim(coalesce(rep->>'plus','')), 600), 'moins', left(btrim(coalesce(rep->>'moins','')), 600)), who)
        on conflict (tache) do update set rep = excluded.rep, par = excluded.par, le = sirh.today();
    elsif x.act = 'sortie' then
      if not sirh.is_staff() then raise exception 'L''entretien de sortie est mené par les RH.'; end if;
      if coalesce(rep->>'motif','') not in ('Rémunération','Évolution de carrière','Management','Conditions de travail','Charge de travail','Mobilité géographique','Projet personnel','Retraite','Fin de contrat','Autre') then raise exception 'Choisissez le motif principal du départ.'; end if;
      if jsonb_typeof(rep->'reco') <> 'number' or (rep->>'reco')::int not between 0 and 10 then raise exception 'Indiquez la note de recommandation (de 0 à 10).'; end if;
      insert into parc_reponses(tache, kind, rep, par) values (x.id, 'sortie', jsonb_build_object('motif', rep->>'motif', 'reco', (rep->>'reco')::int, 'txt', left(btrim(coalesce(rep->>'txt','')), 800)), who)
        on conflict (tache) do update set rep = excluded.rep, par = excluded.par, le = sirh.today();
      cm := 'Entretien de sortie mené';  -- le contenu reste dans parc_reponses (RH seulement)
    elsif x.act = 'remplacer' then
      if jsonb_typeof(rep->'remplacer') <> 'boolean' then raise exception 'Indiquez si le poste est remplacé.'; end if;
      if (rep->>'remplacer')::boolean then
        -- fourchette du poste (médiane des salaires du même poste et de la même catégorie, 3 personnes au moins), jamais le salaire du partant
        select percentile_cont(0.5) within group (order by v.salaire) into sal from employees e join employees_private v on v.id = e.id
          where e.poste = em.poste and e.csp = em.csp and e.id <> p.emp having count(*) >= 3;
        if sal is null then select percentile_cont(0.5) within group (order by v.salaire) into sal from employees e join employees_private v on v.id = e.id where e.csp = em.csp and e.id <> p.emp; end if;
        sal := coalesce(sal, 25000);
        insert into postes(titre, dept, site, manager, csp, contrat, temps, smin, smax, motif, descr, par)
        values (left(coalesce(em.poste,'Poste'), 80), em.dept, em.site, coalesce(sirh.mgr_of(p.emp), who), coalesce(em.csp,'Employé'), coalesce(em.contrat,'CDI'), coalesce(em.temps,'Temps plein'),
          round(sal * 0.92, -2), round(sal * 1.10, -2), 'remplacement', 'Remplacement de ' || sirh.full_name(p.emp) || ' (départ le ' || sirh.fd((p.dates->>'pivot')::date) || ').', who) returning id into post;
        update parcours set infos = infos || jsonb_build_object('poste', post) where id = p.id;
        res := jsonb_build_object('poste', post);
        cm := 'Demande de recrutement créée, à valider par la direction' || coalesce(' · ' || nullif(btrim(cm),''), '');
        perform sirh.audit('Demande de recrutement', coalesce(sirh.mgr_of(p.emp), who), coalesce(em.poste,'') || ' · remplacement de ' || sirh.full_name(p.emp));
      else
        if char_length(btrim(coalesce(cm,''))) < 5 then raise exception 'Expliquez pourquoi le poste n''est pas remplacé (5 caractères au moins).'; end if;
        cm := 'Poste non remplacé · ' || btrim(cm);
      end if;
    elsif x.act = 'stc' then
      res := jsonb_build_object('cp', rep->'cp', 'precarite', rep->'precarite');
      cm := coalesce(nullif(btrim(cm),''), '') ;
    end if;
  end if;
  update parc_taches set statut = ns, comm = left(btrim(coalesce(cm,'')), 600), fait_le = case when ns = 'a_faire' then null else sirh.today() end, fait_par = case when ns = 'a_faire' then null else who end where id = x.id;
  if not sirh.seeding() then
    perform sirh.audit(case ns when 'fait' then 'Parcours : tâche faite' when 'na' then 'Parcours : tâche non applicable' else 'Parcours : tâche rouverte' end, p.emp,
      case when p.type = 'arrivee' then 'Arrivée' else 'Départ' end || ' · ' || x.t || coalesce(' · ' || nullif(btrim(coalesce(cm,'')),''), ''));
  end if;
  -- parcours terminé quand toutes les tâches obligatoires sont traitées
  select * into p from parcours where id = p.id;
  if p.statut = 'en_cours' and not exists(select 1 from parc_taches z where z.parcours = p.id and z.oblig and z.statut = 'a_faire') then
    update parcours set statut = 'termine', clos = sirh.today() where id = p.id;
    update parc_taches set statut = 'na', comm = 'Parcours clos', fait_le = sirh.today(), fait_par = who where parcours = p.id and statut = 'a_faire';
    if not sirh.seeding() then
      perform sirh.audit(case when p.type = 'arrivee' then 'Parcours d''arrivée terminé' else 'Parcours de départ terminé' end, p.emp, sirh.full_name(p.emp));
      perform sirh.notify(sirh.mgr_of(p.emp), 'ok', 'echeance', case when p.type = 'arrivee' then 'Parcours d''arrivée terminé : ' else 'Départ clôturé : ' end || sirh.full_name(p.emp) || '.', '#arrivees');
    end if;
    res := res || '{"termine":true}';
  elsif ns = 'fait' then
    perform sirh.parc_prevenir(p.id, (select array_agg(z.k) from parc_taches z where z.parcours = p.id and x.k = any(z.apres)));
  end if;
  return res;
end $$;
-- réaffecter une tâche, reporter une arrivée, annuler un parcours (RH)
create or replace function sirh.parc_resp(t bigint, resp text) returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare x parc_taches;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into x from parc_taches where id = t; if x.id is null then raise exception 'Tâche introuvable.'; end if;
  if x.statut <> 'a_faire' then raise exception 'La tâche est déjà traitée.'; end if;
  if x.qui = 'salarie' then raise exception 'Cette tâche revient au salarié lui-même.'; end if;
  if not exists(select 1 from employees where id = resp and not recrue) then raise exception 'Responsable introuvable.'; end if;
  update parc_taches set resp = parc_resp.resp where id = t;
  perform sirh.audit('Parcours : tâche réaffectée', (select emp from parcours where id = x.parcours), x.t || ' · confiée à ' || sirh.full_name(resp));
  if not sirh.seeding() then perform sirh.notify(resp, 'att', 'echeance', 'Une tâche vous est confiée : « ' || x.t || ' » (' || sirh.full_name((select emp from parcours where id = x.parcours)) || '), échéance le ' || sirh.fd(x.echeance) || '.', '#arrivees'); end if;
end $$;
create or replace function sirh.parc_reporter(p bigint, d date) returns void language plpgsql security definer set search_path = sirh as $$
declare x parcours; em employees; nd jsonb;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into x from parcours where id = p for update; if x.id is null or x.statut <> 'en_cours' then raise exception 'Parcours introuvable ou clos.'; end if;
  if x.type <> 'arrivee' then raise exception 'Pour un départ, annulez puis déclarez-le de nouveau avec les bonnes dates.'; end if;
  select * into em from employees where id = x.emp;
  if (x.dates->>'pivot')::date <= sirh.today() then raise exception 'Le salarié est déjà arrivé : la date d''arrivée ne peut plus être reportée.'; end if;
  if d is null or d <= sirh.today() or d > sirh.today() + 180 then raise exception 'Choisissez une nouvelle date d''arrivée dans les 6 prochains mois.'; end if;
  update employees set entree = d where id = x.emp;
  nd := sirh.parc_dates_arrivee(x.emp);
  update parcours set dates = nd where id = p;
  update parc_taches t set echeance = (nd->>t.ref)::date + case when t.act = 'essai' then - sirh.prevenance(d, (nd->>'essai')::date - 14) else t.j end where t.parcours = p and t.statut = 'a_faire' and nd ? t.ref;
  perform sirh.audit('Arrivée reportée', x.emp, to_char((x.dates->>'pivot')::date, 'DD/MM/YYYY') || ' → ' || to_char(d, 'DD/MM/YYYY'));
end $$;
create or replace function sirh.parc_annuler(p bigint, raison text) returns void language plpgsql security definer set search_path = sirh as $$
declare x parcours;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into x from parcours where id = p for update; if x.id is null or x.statut <> 'en_cours' then raise exception 'Parcours introuvable ou déjà clos.'; end if;
  if char_length(btrim(coalesce(raison,''))) < 5 then raise exception 'Indiquez le motif de l''annulation (5 caractères au moins).'; end if;
  update parcours set statut = 'annule', clos = sirh.today(), motif_annul = btrim(raison) where id = p;
  perform sirh.audit(case when x.type = 'arrivee' then 'Parcours d''arrivée annulé' else 'Départ annulé' end, x.emp, btrim(raison));
end $$;

-- modèles et référents (RH)
create or replace function sirh.parc_modele_maj(code text, taches jsonb) returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare x jsonb; ks text[] := '{}'; a text; n int := 0; refs text[];
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if code not in ('ARR','DEP') then raise exception 'Modèle inconnu.'; end if;
  refs := case when code = 'ARR' then array['pivot','essai','mi'] else array['pivot','d0','retract','envoi','homol','ent','notif'] end;
  if jsonb_typeof(taches) <> 'array' or jsonb_array_length(taches) = 0 or jsonb_array_length(taches) > 60 then raise exception 'Le modèle compte de 1 à 60 tâches.'; end if;
  for x in select * from jsonb_array_elements(taches) loop
    n := n + 1;
    if coalesce(x->>'k','') !~ '^[a-z0-9]{1,12}$' or x->>'k' = any(ks) then raise exception 'Tâche % : identifiant manquant ou en double.', n; end if;
    if char_length(btrim(coalesce(x->>'t',''))) not between 5 and 140 then raise exception 'Tâche % : le libellé compte de 5 à 140 caractères.', n; end if;
    if coalesce(x->>'qui','') not in ('rh','paie','manager','it','sg','salarie','parrain') then raise exception 'Tâche « % » : responsable inconnu.', x->>'t'; end if;
    if coalesce(x->>'ref','') <> all(refs) then raise exception 'Tâche « % » : date de référence inconnue.', x->>'t'; end if;
    if jsonb_typeof(x->'j') <> 'number' or (x->>'j')::int not between -120 and 180 then raise exception 'Tâche « % » : l''échéance doit se situer entre 120 jours avant et 180 jours après la date de référence.', x->>'t'; end if;
    if x->>'qui' = 'parrain' and code = 'DEP' then raise exception 'Tâche « % » : pas de parrain dans un départ.', x->>'t'; end if;
    for a in select * from jsonb_array_elements_text(coalesce(x->'apres','[]')) loop
      if a <> all(ks) then raise exception 'Tâche « % » : elle ne peut dépendre que d''une tâche placée avant elle.', x->>'t'; end if;
    end loop;
    if x->>'act' is not null and x->>'act' not in ('parrain','essai','etonnement','sortie','remplacer','stc') then raise exception 'Tâche « % » : action inconnue.', x->>'t'; end if;
    ks := ks || (x->>'k');
  end loop;
  if code = 'ARR' and not exists(select 1 from jsonb_array_elements(taches) y where y->>'act' = 'essai') then raise exception 'Le modèle d''arrivée doit garder la décision de fin de période d''essai.'; end if;
  if code = 'DEP' and not exists(select 1 from jsonb_array_elements(taches) y where y->>'k' = 'x8') then raise exception 'Le modèle de départ doit garder la remise des documents de fin de contrat.'; end if;
  update parc_modeles set taches = parc_modele_maj.taches, maj = sirh.today(), maj_par = sirh.me() where parc_modeles.code = parc_modele_maj.code;
  perform sirh.audit('Modèle de parcours modifié', '', case when code = 'ARR' then 'Arrivée' else 'Départ' end || ' · ' || n || ' tâches (s''applique aux nouveaux parcours)');
end $$;
create or replace function sirh.parc_referents(cfgv jsonb) returns void language plpgsql security definer set search_path = sirh as $$
declare kk text; c jsonb := sirh.parc_cfg(); o jsonb := c;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  foreach kk in array array['rh','paie','it','sg'] loop
    if cfgv ? kk then
      if not exists(select 1 from employees where id = cfgv->>kk and not recrue) then raise exception 'Référent introuvable.'; end if;
      c := c || jsonb_build_object(kk, cfgv->>kk);
    end if;
  end loop;
  if cfgv ? 'preavis' then
    foreach kk in array array['Ouvrier','Employé','Agent de maîtrise','Cadre'] loop
      if jsonb_typeof(cfgv->'preavis'->kk) <> 'number' or (cfgv->'preavis'->>kk)::int not between 0 and 6 then raise exception 'Préavis de démission (%) : de 0 à 6 mois.', kk; end if;
    end loop;
    c := c || jsonb_build_object('preavis', cfgv->'preavis');
  end if;
  perform set_config('sirh.parc_ok', 'on', true);
  insert into settings(k, v) values ('parcours', c - 'essai') on conflict (k) do update set v = excluded.v;
  perform set_config('sirh.parc_ok', '', true);
  perform sirh.audit('Référents des parcours modifiés', '', (select string_agg(case z.n when 'rh' then 'RH' when 'paie' then 'paie' when 'it' then 'informatique' when 'sg' then 'services généraux' else 'préavis' end, ', ')
    from unnest(array['rh','paie','it','sg','preavis']) z(n) where o->z.n is distinct from c->z.n));
  -- les tâches encore à faire suivent le nouveau référent
  update parc_taches t set resp = c->>t.qui from parcours x where x.id = t.parcours and x.statut = 'en_cours' and t.statut = 'a_faire' and t.qui in ('rh','paie','it','sg') and t.resp is distinct from c->>t.qui and o->>t.qui = t.resp;
end $$;

-- bilan (RH et direction) : parcours, retards par responsable, périodes d'essai, rapport d'étonnement, motifs de départ (agrégés)
create or replace function sirh.parc_bilan() returns jsonb language plpgsql stable security definer set search_path = sirh as $$
declare tj date := sirh.today();
begin
  if not (sirh.is_staff() or sirh.has_role('direction')) then raise exception 'Réservé aux RH et à la direction.'; end if;
  return jsonb_build_object(
    'arrivees', (select count(*) from parcours where type = 'arrivee' and statut = 'en_cours'),
    'departs', (select count(*) from parcours where type = 'depart' and statut = 'en_cours'),
    'retards', (select coalesce(jsonb_object_agg(qui, n), '{}') from (select qui, count(*) n from parc_taches z join parcours x on x.id = z.parcours where x.statut = 'en_cours' and z.statut = 'a_faire' and z.echeance < tj group by qui) a),
    'a_lheure', (select round(100.0 * count(*) filter (where fait_le <= echeance) / nullif(count(*), 0)) from parc_taches where statut = 'fait'),
    'essai', (select jsonb_build_object('confirme', count(*) filter (where infos->>'essai' = 'confirme'), 'rompu', count(*) filter (where infos->>'essai' = 'rompu'),
       'renouvele', count(*) filter (where dates ? 'essai2'), 'a_decider', count(*) filter (where statut = 'en_cours' and infos->>'essai' is null and dates ? 'essai')) from parcours where type = 'arrivee'),
    'etonnement', (select jsonb_build_object('n', count(*), 'accueil', round(avg((rep->>'accueil')::numeric), 1), 'poste', round(avg((rep->>'poste')::numeric), 1),
       'outils', round(avg((rep->>'outils')::numeric), 1), 'equipe', round(avg((rep->>'equipe')::numeric), 1)) from parc_reponses where kind = 'etonnement'),
    -- motifs de départ : agrégés, et pas de détail en dessous de 3 entretiens (les réponses restent confidentielles)
    'sortie', (select case when count(*) < 3 then jsonb_build_object('n', count(*)) else jsonb_build_object('n', count(*), 'reco', round(avg((rep->>'reco')::numeric), 1),
       'motifs', (select jsonb_object_agg(m, c) from (select rep->>'motif' m, count(*) c from parc_reponses where kind = 'sortie' group by 1) z)) end from parc_reponses where kind = 'sortie'),
    'motifs_depart', (select coalesce(jsonb_object_agg(motif, n), '{}') from (select motif, count(*) n from parcours where type = 'depart' and statut <> 'annule' group by 1) a));
end $$;

revoke all on function sirh.parc_arrivee(text), sirh.parc_simuler(text,text,date,date,boolean), sirh.parc_depart(text,text,date,date,boolean,text), sirh.parc_maj(bigint,text,text,jsonb),
  sirh.parc_resp(bigint,text), sirh.parc_reporter(bigint,date), sirh.parc_annuler(bigint,text), sirh.parc_modele_maj(text,jsonb), sirh.parc_referents(jsonb), sirh.parc_bilan() from public, anon;
grant execute on function sirh.parc_arrivee(text), sirh.parc_simuler(text,text,date,date,boolean), sirh.parc_depart(text,text,date,date,boolean,text), sirh.parc_maj(bigint,text,text,jsonb),
  sirh.parc_resp(bigint,text), sirh.parc_reporter(bigint,date), sirh.parc_annuler(bigint,text), sirh.parc_modele_maj(text,jsonb), sirh.parc_referents(jsonb), sirh.parc_bilan() to authenticated;
revoke all on function sirh.parc_creer(text,text,text,jsonb,text), sirh.parc_prevenir(bigint,text[]), sirh.parc_dates_depart(text,text,date,date,boolean), sirh.parc_dates_arrivee(text),
  sirh.parc_qui(text,text,text), sirh.parc_si(jsonb,sirh.employees,text) from public, anon, authenticated;

-- modèles livrés (la remise à zéro les rétablit)
create or replace function sirh.parc_modeles_seed() returns void language sql security definer set search_path = sirh as $$
  insert into parc_modeles(code, libelle, taches) values ('ARR', 'Arrivée', $j$[{"k": "a1", "t": "Envoyer le contrat de travail pour signature", "qui": "rh", "ref": "pivot", "j": -21, "oblig": true, "apres": []}, {"k": "a2", "t": "Recevoir le contrat signé", "qui": "rh", "ref": "pivot", "j": -14, "apres": ["a1"], "oblig": true}, {"k": "a5", "t": "Désigner un parrain ou une marraine", "qui": "manager", "ref": "pivot", "j": -14, "oblig": true, "act": "parrain", "aide": "Un collègue expérimenté de l'équipe ou du site, qui n'est pas le manager : il accompagne l'arrivant pendant ses premières semaines.", "apres": []}, {"k": "a4", "t": "Réunir le dossier administratif (pièce d'identité, RIB, carte Vitale, justificatif de domicile)", "qui": "paie", "ref": "pivot", "j": -7, "apres": ["a2"], "oblig": false}, {"k": "a10", "t": "Envoyer à l'arrivant le programme de sa première semaine", "qui": "manager", "ref": "pivot", "j": -5, "apres": ["a5"], "oblig": false}, {"k": "a16b", "t": "Organiser l'examen médical d'aptitude avant l'affectation", "qui": "rh", "ref": "pivot", "j": -3, "si": {"dept": ["Production", "Logistique"]}, "oblig": true, "aide": "Poste à risque (conduite d'engins, port de charges, machines) : suivi individuel renforcé, l'examen d'aptitude a lieu avant l'affectation au poste.", "apres": []}, {"k": "a6", "t": "Créer les accès (compte, messagerie ou badge de pointage)", "qui": "it", "ref": "pivot", "j": -3, "apres": ["a2"], "oblig": true}, {"k": "a7", "t": "Préparer le poste de travail (ordinateur, téléphone)", "qui": "it", "ref": "pivot", "j": -3, "apres": ["a2"], "si": {"csp": ["Cadre", "Agent de maîtrise", "Employé"]}, "oblig": false}, {"k": "a8", "t": "Préparer le badge d'accès et le vestiaire", "qui": "sg", "ref": "pivot", "j": -3, "apres": ["a2"], "oblig": false}, {"k": "a9", "t": "Fournir les équipements de protection individuelle (EPI) à la bonne taille", "qui": "sg", "ref": "pivot", "j": -3, "si": {"dept": ["Production", "Logistique"]}, "oblig": true, "apres": []}, {"k": "a3", "t": "Faire la déclaration préalable à l'embauche (DPAE)", "qui": "rh", "ref": "pivot", "j": -1, "apres": ["a2"], "oblig": true, "aide": "Au plus tôt 8 jours avant l'embauche et au plus tard juste avant la prise de poste, auprès de l'URSSAF."}, {"k": "a11", "t": "Accueillir l'arrivant et le présenter à l'équipe", "qui": "manager", "ref": "pivot", "j": 0, "oblig": true, "apres": []}, {"k": "a12", "t": "Former l'arrivant à la sécurité de son poste", "qui": "manager", "ref": "pivot", "j": 0, "si": {"dept": ["Production", "Logistique", "Qualité"]}, "oblig": true, "aide": "Formation pratique et appropriée à la sécurité, à l'embauche (art. L4141-2 du Code du travail).", "apres": []}, {"k": "a13", "t": "Remettre le livret d'accueil, le règlement intérieur et la charte informatique", "qui": "rh", "ref": "pivot", "j": 0, "apres": [], "oblig": false}, {"k": "a14", "t": "Lire le livret d'accueil et signer la charte informatique", "qui": "salarie", "ref": "pivot", "j": 2, "apres": ["a13"], "oblig": false}, {"k": "a15", "t": "Affilier l'arrivant à la mutuelle et à la prévoyance", "qui": "paie", "ref": "pivot", "j": 7, "apres": ["a4"], "oblig": true}, {"k": "a17", "t": "Faire un point d'étape avec l'arrivant", "qui": "parrain", "ref": "pivot", "j": 7, "apres": ["a5"], "oblig": false}, {"k": "a18", "t": "Remplir le rapport d'étonnement", "qui": "salarie", "ref": "pivot", "j": 30, "act": "etonnement", "aide": "Un mois après l'arrivée : ce qui a surpris, ce qui a aidé, ce qui manque. Le manager et les RH le lisent pour améliorer l'accueil.", "apres": [], "oblig": false}, {"k": "a16", "t": "Planifier la visite d'information et de prévention", "qui": "rh", "ref": "pivot", "j": 45, "oblig": true, "aide": "Dans les 3 mois suivant la prise de poste (art. R4624-10 du Code du travail), auprès du service de prévention et de santé au travail.", "apres": []}, {"k": "a19", "t": "Faire le point de mi-période d'essai", "qui": "manager", "ref": "mi", "j": 0, "aide": "Un échange structuré sur les objectifs, l'intégration et les besoins de formation, avant la décision de fin d'essai.", "apres": [], "oblig": false}, {"k": "a20", "t": "Décider de la fin de la période d'essai", "qui": "manager", "ref": "essai", "j": -14, "apres": ["a19"], "oblig": true, "act": "essai", "aide": "Confirmer, renouveler (une fois, si la convention collective et le contrat le prévoient, avec l'accord écrit du salarié) ou rompre. L'échéance tient compte du délai de prévenance de l'employeur : 2 semaines après un mois de présence, 1 mois après 3 mois (art. L1221-25)."}, {"k": "a21", "t": "Faire le bilan d'intégration à 3 mois", "qui": "rh", "ref": "pivot", "j": 90, "apres": ["a18"], "oblig": false}]$j$::jsonb), ('DEP', 'Départ', $j$[{"k": "r1", "t": "Mener le ou les entretiens préalables à la convention", "qui": "rh", "ref": "d0", "j": -7, "si": {"motif": ["rupture"]}, "oblig": true, "aide": "Au moins un entretien entre l'employeur et le salarié, qui peut se faire assister.", "apres": []}, {"k": "r2", "t": "Signer la convention de rupture et en remettre un exemplaire au salarié", "qui": "rh", "ref": "d0", "j": 0, "apres": ["r1"], "si": {"motif": ["rupture"]}, "oblig": true}, {"k": "r3", "t": "Vérifier qu'aucune partie ne s'est rétractée (15 jours calendaires)", "qui": "rh", "ref": "retract", "j": 0, "apres": ["r2"], "si": {"motif": ["rupture"]}, "oblig": true, "aide": "Chaque partie peut se rétracter pendant 15 jours calendaires après la signature (art. L1237-13)."}, {"k": "r4", "t": "Envoyer la demande d'homologation en ligne (TéléRC)", "qui": "rh", "ref": "envoi", "j": 0, "apres": ["r3"], "si": {"motif": ["rupture"]}, "oblig": true}, {"k": "r5", "t": "Constater l'homologation (15 jours ouvrables d'instruction)", "qui": "rh", "ref": "homol", "j": 0, "apres": ["r4"], "si": {"motif": ["rupture"]}, "oblig": true, "aide": "Sans réponse de l'administration dans les 15 jours ouvrables, l'homologation est acquise. Le contrat prend fin au plus tôt le lendemain (art. L1237-14)."}, {"k": "l1", "t": "Envoyer la convocation à l'entretien préalable (recommandé ou remise en main propre)", "qui": "rh", "ref": "d0", "j": 0, "si": {"motif": ["licenciement"]}, "oblig": true, "apres": []}, {"k": "l2", "t": "Mener l'entretien préalable", "qui": "manager", "ref": "ent", "j": 0, "apres": ["l1"], "si": {"motif": ["licenciement"]}, "oblig": true, "aide": "Au moins 5 jours ouvrables après la présentation de la convocation (art. L1232-2). Le salarié peut se faire assister."}, {"k": "l3", "t": "Notifier le licenciement par lettre recommandée", "qui": "rh", "ref": "notif", "j": 0, "apres": ["l2"], "si": {"motif": ["licenciement"]}, "oblig": true, "aide": "Au moins 2 jours ouvrables après l'entretien (art. L1232-6). Le préavis court à la présentation de la lettre."}, {"k": "d1", "t": "Accuser réception de la lettre de démission", "qui": "rh", "ref": "d0", "j": 2, "si": {"motif": ["demission"]}, "oblig": true, "apres": []}, {"k": "t1", "t": "Accuser réception de la demande de départ à la retraite", "qui": "rh", "ref": "d0", "j": 2, "si": {"motif": ["retraite"]}, "oblig": true, "apres": []}, {"k": "e1", "t": "Notifier par écrit la rupture de la période d'essai", "qui": "rh", "ref": "d0", "j": 0, "si": {"motif": ["fin_essai"]}, "oblig": true, "aide": "Le délai de prévenance ne prolonge pas la période d'essai : s'il n'est pas respecté, la part non effectuée est indemnisée.", "apres": []}, {"k": "c1", "t": "Informer le salarié de la fin du CDD ou lui proposer un CDI", "qui": "manager", "ref": "pivot", "j": -30, "si": {"motif": ["fin_cdd"]}, "apres": [], "oblig": false}, {"k": "x1", "t": "Décider du remplacement du poste", "qui": "manager", "ref": "pivot", "j": -30, "act": "remplacer", "si": {"motif": ["demission", "rupture", "licenciement", "retraite", "fin_cdd"]}, "aide": "Remplacer : une demande de recrutement est créée pour ce poste, à faire valider par la direction.", "apres": [], "oblig": false}, {"k": "x2", "t": "Organiser la passation (dossiers en cours, contacts, documents partagés)", "qui": "manager", "ref": "pivot", "j": -15, "apres": [], "oblig": false}, {"k": "x3", "t": "Mener l'entretien de sortie", "qui": "rh", "ref": "pivot", "j": -5, "act": "sortie", "aide": "Facultatif pour le salarié. Ses réponses restent confidentielles : seuls les RH les lisent, la direction n'en voit que la synthèse.", "apres": [], "oblig": false}, {"k": "t2", "t": "Calculer l'indemnité de départ à la retraite", "qui": "paie", "ref": "pivot", "j": -15, "si": {"motif": ["retraite"]}, "oblig": true, "aide": "Selon l'ancienneté et la convention collective, si elle est plus favorable que la loi.", "apres": []}, {"k": "x7", "t": "Calculer le solde de tout compte (salaire, congés non pris, indemnités)", "qui": "paie", "ref": "pivot", "j": -3, "act": "stc", "oblig": true, "apres": ["l3", "r5"]}, {"k": "c2", "t": "Verser l'indemnité de fin de contrat (10 % de la rémunération brute)", "qui": "paie", "ref": "pivot", "j": 0, "si": {"motif": ["fin_cdd"]}, "apres": ["x7"], "aide": "Sauf exceptions : embauche en CDI à la suite du CDD, refus d'un CDI équivalent, contrat saisonnier ou d'usage (art. L1243-8 et suivants).", "oblig": false}, {"k": "x4", "t": "Récupérer le matériel (ordinateur, téléphone, outillage)", "qui": "it", "ref": "pivot", "j": 0, "oblig": true, "apres": ["l3", "r5"]}, {"k": "x5", "t": "Désactiver les accès le soir du dernier jour", "qui": "it", "ref": "pivot", "j": 0, "oblig": true, "aide": "Comptes, messagerie, VPN et badges : ce qui reste ouvert après le départ est un risque de sécurité.", "apres": ["l3", "r5"]}, {"k": "x6", "t": "Récupérer le badge et les EPI", "qui": "sg", "ref": "pivot", "j": 0, "apres": ["l3", "r5"], "oblig": false}, {"k": "x8", "t": "Remettre les documents de fin de contrat : certificat de travail, attestation France Travail, reçu pour solde de tout compte", "qui": "rh", "ref": "pivot", "j": 0, "apres": ["x7"], "oblig": true}, {"k": "x9", "t": "Informer le salarié de la portabilité de la mutuelle et de la prévoyance", "qui": "rh", "ref": "pivot", "j": 0, "aide": "Jusqu'à 12 mois, si le salarié est indemnisé par France Travail.", "apres": [], "oblig": false}, {"k": "x10", "t": "Inscrire la sortie au registre unique du personnel", "qui": "rh", "ref": "pivot", "j": 1, "oblig": true, "apres": []}, {"k": "x11", "t": "Mettre à jour l'organigramme et le centre de coûts", "qui": "rh", "ref": "pivot", "j": 1, "apres": [], "oblig": false}]$j$::jsonb)
  on conflict (code) do update set libelle = excluded.libelle, taches = excluded.taches, maj = sirh.today(), maj_par = null $$;

-- jeu de démo, daté par rapport au jour : arrivées et départs à différents stades
create or replace function sirh.parc_seed() returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare t date := sirh.today(); pid bigint; r record; e text; d jsonb;
  -- marque faites les tâches échues (sauf celles qu'on veut voir en retard)
  begin_done text[];
begin
  perform set_config('sirh.seeding', 'on', true);
  delete from parcours where true; delete from settings where k = 'parcours';
  perform sirh.parc_modeles_seed();
  delete from employees where id = 'S9001';
  -- 1. arrivée à venir (chargé de communication au marketing, arrivée dans 10 jours) ; marraine déjà désignée
  insert into employees(id, prenom, nom, sexe, dept, site, poste, csp, contrat, temps, entree, manager, email, cp, recrue)
  values ('S9001', 'Nathan', 'Rocher', 'H', 'Marketing', 'Lyon', 'Chargé de communication', 'Employé', 'CDI', 'Temps plein', t + 10, 'S0345', 'nathan.rocher.9001@silvaro.fr', 0, true);
  insert into employees_private(id, naissance, salaire) values ('S9001', null, 31200) on conflict (id) do update set salaire = excluded.salaire;
  pid := sirh.parc_creer('S9001', 'arrivee', null, sirh.parc_dates_arrivee('S9001'), 'S0406');
  e := (select id from employees where manager = 'S0345' and not recrue and entree < t - 730 order by id limit 1);
  update parcours set parrain = e, cree = t - 12 where id = pid;
  update parc_taches set resp = e where parcours = pid and qui = 'parrain';
  update parc_taches set statut = 'fait', fait_le = echeance, fait_par = resp, comm = case when k = 'a5' then 'Parrain : ' || sirh.full_name(e) else '' end where parcours = pid and k in ('a1','a2','a5');
  -- 2. arrivées récentes : on prend les dernières entrées réelles
  for r in select id, entree from employees where not recrue and entree between t - 75 and t - 10 and id not in ('S0172','S0575','S0406','S0445') order by entree desc limit 6 loop
    pid := sirh.parc_creer(r.id, 'arrivee', null, sirh.parc_dates_arrivee(r.id), 'S0406');
    update parcours set cree = r.entree - 25 where id = pid;
    -- parrain : un collègue de la même équipe
    update parcours x set parrain = (select z.id from employees z where z.manager = (select manager from employees where id = r.id) and z.id <> r.id and not z.recrue and z.entree < t - 365 order by z.id limit 1) where x.id = pid;
    update parc_taches z set resp = x.parrain from parcours x where x.id = pid and z.parcours = pid and z.qui = 'parrain';
    update parc_taches z set statut = 'fait', fait_le = least(z.echeance, t - 1), fait_par = z.resp,
      comm = case when z.k = 'a5' then coalesce('Parrain : ' || sirh.full_name((select parrain from parcours where id = pid)), '') else '' end
    where z.parcours = pid and z.echeance < t and z.k not in ('a15','a16');
  end loop;
  -- quelques retards réalistes : l'affiliation mutuelle d'une arrivée, la visite médicale d'une autre
  update parc_taches set statut = 'fait', fait_le = echeance + 2, fait_par = resp where id in (select z.id from parc_taches z join parcours x on x.id = z.parcours where x.type = 'arrivee' and z.k = 'a15' and z.echeance < t order by z.echeance limit 3);
  update parc_taches set statut = 'fait', fait_le = echeance - 5, fait_par = resp where id in (select z.id from parc_taches z join parcours x on x.id = z.parcours where x.type = 'arrivee' and z.k = 'a16' and z.echeance < t order by z.echeance limit 1);
  -- rapports d'étonnement déjà remplis
  for r in select z.id, z.parcours from parc_taches z where z.k = 'a18' and z.statut = 'fait' loop
    insert into parc_reponses(tache, kind, rep, par, le) values (r.id, 'etonnement', jsonb_build_object('accueil', 4 + (r.id % 2), 'poste', 3 + (r.id % 3) / 2, 'outils', 3 + (r.id % 2),
      'equipe', 4 + (r.id % 2) * (r.parcours % 2), 'plus', 'Un accueil préparé : poste prêt, badge et planning de la première semaine.', 'moins', 'Les accès à certains outils sont arrivés après quelques jours.'),
      (select emp from parcours where id = r.parcours), (select fait_le from parc_taches where id = r.id));
  end loop;
  -- périodes d'essai décidées (confirmées) quand l'échéance est passée
  update parcours x set infos = infos || '{"essai":"confirme"}' where x.type = 'arrivee' and exists(select 1 from parc_taches z where z.parcours = x.id and z.act = 'essai' and z.statut = 'fait');
  update parc_taches set comm = 'Période d''essai confirmée' where act = 'essai' and statut = 'fait';
  update parcours x set statut = 'termine', clos = t - 1 where x.statut = 'en_cours' and not exists(select 1 from parc_taches z where z.parcours = x.id and z.oblig and z.statut = 'a_faire');
  -- 3. départs : démission dans l'équipe du manager de démo (préavis en cours, décision de remplacement en retard)
  d := sirh.parc_dates_depart('S0216', 'demission', t - 10, null, false);
  pid := sirh.parc_creer('S0216', 'depart', 'demission', d, 'S0406'); update parcours set cree = t - 10, infos = '{"comm":"Projet de reconversion professionnelle."}' where id = pid;
  update parc_taches set statut = 'fait', fait_le = echeance, fait_par = resp where parcours = pid and k = 'd1';
  -- rupture conventionnelle signée il y a 6 jours (délai de rétractation en cours)
  select x.id into e from employees x where x.dept = 'Commercial' and x.csp = 'Cadre' and not x.recrue and x.entree < t - 1500 and not exists(select 1 from employees y where y.manager = x.id) order by x.id limit 1;
  d := sirh.parc_dates_depart(e, 'rupture', t - 6, null, false);
  d := d || jsonb_build_object('pivot', (date_trunc('month', (d->>'homol')::date) + interval '1 month' - interval '1 day')::date);
  pid := sirh.parc_creer(e, 'depart', 'rupture', d, 'S0406'); update parcours set cree = t - 20 where id = pid;
  update parc_taches set statut = 'fait', fait_le = echeance, fait_par = resp where parcours = pid and k in ('r1','r2');
  -- départ à la retraite dans 7 semaines
  select x.id into e from employees x join employees_private p on p.id = x.id where p.naissance <= make_date(extract(year from t)::int - 63, 1, 1) and not x.recrue and x.entree < t - 3650
    and not exists(select 1 from employees y where y.manager = x.id) and x.id not in ('S0172','S0575','S0406','S0445') order by x.id limit 1;
  if e is not null then
    d := sirh.parc_dates_depart(e, 'retraite', t - 30, (t + 49), false);
    pid := sirh.parc_creer(e, 'depart', 'retraite', d, 'S0406'); update parcours set cree = t - 29 where id = pid;
    update parc_taches set statut = 'fait', fait_le = echeance, fait_par = resp where parcours = pid and echeance < t;
  end if;
  -- fin d'un CDD dans 2 semaines
  select x.id into e from employees x where x.contrat = 'CDD' and not x.recrue and x.id not in ('S0172','S0575','S0406','S0445') order by x.entree desc limit 1;
  if e is not null then
    d := sirh.parc_dates_depart(e, 'fin_cdd', null, t + 14, false);
    pid := sirh.parc_creer(e, 'depart', 'fin_cdd', d, 'S0406'); update parcours set cree = t - 20 where id = pid;
    update parc_taches set statut = 'fait', fait_le = echeance, fait_par = resp, comm = 'CDI non proposé : surcroît d''activité terminé' where parcours = pid and k = 'c1';
  end if;
  -- départs terminés (pour le bilan) : entretiens de sortie anonymisés dans le bilan
  for r in select y.id, row_number() over (order by y.id) n from (select x.id from employees x where not recrue and x.dept in ('Production','Logistique','Commercial','R&D') and x.entree < t - 900
      and not exists(select 1 from employees z where z.manager = x.id) and x.id not in ('S0172','S0575','S0406','S0445','S0216') order by x.id desc limit 4) y loop
    d := sirh.parc_dates_depart(r.id, 'demission', t - 80 + r.n::int * 5, null, true) || jsonb_build_object('pivot', t - 20 - r.n::int * 6);
    pid := sirh.parc_creer(r.id, 'depart', 'demission', d, 'S0406');
    update parcours set statut = 'termine', clos = t - 18 - r.n::int * 6, cree = t - 80 + r.n::int * 5 where id = pid;
    update parc_taches set statut = case when act = 'remplacer' then 'fait' else 'fait' end, fait_le = least(echeance, t - 20), fait_par = resp,
      comm = case when act = 'remplacer' then 'Poste non remplacé · activité réorganisée' else '' end where parcours = pid;
    insert into parc_reponses(tache, kind, rep, par, le) select z.id, 'sortie', jsonb_build_object('motif', (array['Évolution de carrière','Mobilité géographique','Rémunération','Projet personnel'])[r.n::int],
      'reco', (array[8,7,6,9])[r.n::int], 'txt', ''), 'S0406', z.fait_le from parc_taches z where z.parcours = pid and z.act = 'sortie';
  end loop;
  perform set_config('sirh.seeding', '', true);
end $$;
revoke all on function sirh.parc_seed(), sirh.parc_modeles_seed() from public, anon, authenticated;
select sirh.parc_seed();
notify pgrst, 'reload schema';

-- =====================================================================
-- 20. Plan de développement des compétences : catalogue, demandes (salarié, manager, RH, besoins réglementaires),
--     avis du manager, arbitrage RH sur le budget du centre de coûts, sessions et inscriptions (liste d'attente),
--     émargement, renouvellement des habilitations, évaluations à chaud et à froid
-- =====================================================================
create table if not exists sirh.fo_catalogue(code text primary key check (code ~ '^F-[A-Z0-9]{2,10}$'), titre text not null check (char_length(titre) between 5 and 120),
  domaine text not null check (domaine in ('Sécurité','Management','Métier','Digital','Langues','Qualité','Efficacité professionnelle')),
  type text not null check (type in ('reglementaire','developpement')), modalite text not null default 'Présentiel' check (modalite in ('Présentiel','Distanciel','Mixte')),
  organisme text not null default 'Interne', heures numeric not null check (heures > 0 and heures <= 400), cout numeric not null default 0 check (cout >= 0),
  hab text check (hab in ('caces','elec','sst')), validite int check (validite between 6 and 120), cpf boolean not null default false, actif boolean not null default true,
  descr text not null default '' check (char_length(descr) <= 800));
create table if not exists sirh.fo_sessions(id bigint generated by default as identity primary key, formation text not null references sirh.fo_catalogue(code),
  debut date not null, fin date not null, lieu text not null default '', places int not null check (places between 1 and 60), formateur text not null default '',
  statut text not null default 'planifiee' check (statut in ('planifiee','realisee','annulee')), cree date not null default sirh.today(), par text, check (fin >= debut));
create table if not exists sirh.fo_demandes(id bigint generated by default as identity primary key, emp text not null references sirh.employees(id) on delete cascade,
  formation text references sirh.fo_catalogue(code), titre text not null, origine text not null check (origine in ('salarie','manager','rh','reglementaire')),
  motif text not null default '', annee int not null, statut text not null default 'soumise'
    check (statut in ('soumise','avis_ok','validee','inscrite','realisee','refusee','reportee','annulee')),
  avis text not null default '', avis_par text, avis_le date, decision text not null default '', decide_par text, decide_le date, report_au date,
  cc text, cout numeric not null default 0, hors_budget boolean not null default false, cree date not null default sirh.today(), par text);
create index if not exists fo_dem_emp on sirh.fo_demandes(emp);
create table if not exists sirh.fo_inscriptions(id bigint generated by default as identity primary key, demande bigint not null unique references sirh.fo_demandes(id) on delete cascade,
  session bigint not null references sirh.fo_sessions(id) on delete cascade, emp text not null references sirh.employees(id) on delete cascade,
  statut text not null default 'inscrit' check (statut in ('inscrit','attente','present','absent','annule')), rang int, chaud jsonb, froid jsonb, cree date not null default sirh.today());
create table if not exists sirh.fo_budgets(annee int not null, cc text not null, montant numeric not null check (montant >= 0), maj date not null default sirh.today(), maj_par text, primary key (annee, cc));

alter table sirh.fo_catalogue enable row level security; alter table sirh.fo_sessions enable row level security; alter table sirh.fo_demandes enable row level security;
alter table sirh.fo_inscriptions enable row level security; alter table sirh.fo_budgets enable row level security;
drop policy if exists fc_read on sirh.fo_catalogue; create policy fc_read on sirh.fo_catalogue for select to authenticated using (true);
drop policy if exists fs_read on sirh.fo_sessions; create policy fs_read on sirh.fo_sessions for select to authenticated using (true);
-- une demande : le salarié, son manager (et ses délégués), les RH
drop policy if exists fd_read on sirh.fo_demandes;
create policy fd_read on sirh.fo_demandes for select to authenticated using (sirh.is_staff() or emp = sirh.me() or sirh.me() in (select sirh.deciders(emp)));
drop policy if exists fi_read on sirh.fo_inscriptions;
create policy fi_read on sirh.fo_inscriptions for select to authenticated using (sirh.is_staff() or emp = sirh.me() or sirh.me() in (select sirh.deciders(emp)));
drop policy if exists fb_read on sirh.fo_budgets; create policy fb_read on sirh.fo_budgets for select to authenticated using (sirh.is_staff() or sirh.has_role('direction'));
revoke all on sirh.fo_catalogue, sirh.fo_sessions, sirh.fo_demandes, sirh.fo_inscriptions, sirh.fo_budgets from anon, authenticated;
grant select on sirh.fo_catalogue, sirh.fo_sessions, sirh.fo_demandes, sirh.fo_inscriptions, sirh.fo_budgets to authenticated;
grant all on sirh.fo_catalogue, sirh.fo_sessions, sirh.fo_demandes, sirh.fo_inscriptions, sirh.fo_budgets to service_role;

-- habilitation en cours d'un salarié (un renouvellement ajoute une ligne : la plus récente fait foi)
create or replace function sirh.hab_cur(e text, k text) returns sirh.habilitations language sql stable security definer set search_path = sirh as $$
  select * from habilitations where emp = e and kind = k order by obtenu desc, id desc limit 1 $$;
revoke all on function sirh.hab_cur(text,text) from public, anon, authenticated;
-- centre de coûts imputé : la part principale du rattachement
create or replace function sirh.fo_cc(e text) returns text language sql stable security definer set search_path = sirh as $$
  select v->>'cc' from employees, jsonb_array_elements(cc) v where id = e order by (v->>'p')::numeric desc, v->>'cc' limit 1 $$;
-- budget engagé (validé, inscrit) et réalisé d'un centre sur une année
create or replace function sirh.fo_engage(c text, y int) returns numeric language sql stable security definer set search_path = sirh as $$
  select coalesce(sum(cout), 0) from fo_demandes where cc = c and annee = y and statut in ('validee','inscrite','realisee') $$;
create or replace function sirh.fo_lib(s text) returns text language sql immutable as $$
  select case s when 'soumise' then 'en attente de l''avis du manager' when 'avis_ok' then 'en attente de la décision RH' when 'validee' then 'validée'
    when 'inscrite' then 'inscrite à une session' when 'realisee' then 'réalisée' when 'refusee' then 'refusée' when 'reportee' then 'reportée' else 'annulée' end $$;

-- demander une formation : le salarié pour lui ; le manager pour son équipe ; les RH pour tous
create or replace function sirh.fo_demander(e text, formation text, motif text, annee int default null, titre text default null, cout numeric default null) returns bigint language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare f fo_catalogue; who text := sirh.me(); og text; st_ text; y int := coalesce(annee, extract(year from sirh.today())::int); i bigint; t text; c numeric;
begin
  perform sirh.rec_ecrit();
  if not exists(select 1 from employees x where x.id = e and not x.recrue) then raise exception 'Salarié introuvable.'; end if;
  og := case when sirh.is_staff() then 'rh' when e = who then 'salarie' when who in (select sirh.deciders(e)) then 'manager' else null end;
  if og is null then raise exception 'Vous pouvez demander une formation pour vous-même ou, si vous êtes manager, pour votre équipe.'; end if;
  if y not between extract(year from sirh.today())::int and extract(year from sirh.today())::int + 1 then raise exception 'Choisissez l''année en cours ou la suivante.'; end if;
  if char_length(btrim(coalesce(motif,''))) < 10 then raise exception 'Expliquez le besoin en quelques mots (10 caractères au moins).'; end if;
  if coalesce(formation,'') <> '' then
    select * into f from fo_catalogue x where x.code = formation and x.actif; if f.code is null then raise exception 'Formation inconnue ou retirée du catalogue.'; end if;
    if exists(select 1 from fo_demandes d where d.emp = e and d.formation = f.code and d.statut in ('soumise','avis_ok','validee','inscrite','reportee')) then raise exception 'Une demande est déjà en cours pour cette formation.'; end if;
    t := f.titre; c := f.cout;
    if f.type = 'reglementaire' and og <> 'salarie' then og := case when og = 'rh' then 'reglementaire' else og end; end if;
  else
    if char_length(btrim(coalesce(titre,''))) < 5 then raise exception 'Hors catalogue : indiquez l''intitulé de la formation (5 caractères au moins).'; end if;
    if cout is null or cout < 0 or cout > 20000 then raise exception 'Hors catalogue : indiquez le coût estimé (de 0 à 20 000 €).'; end if;
    t := btrim(titre); c := cout;
  end if;
  -- la demande d'un salarié passe d'abord par son manager ; celle d'un manager ou des RH va directement à l'arbitrage RH
  st_ := case when og = 'salarie' and sirh.mgr_of(e) is not null then 'soumise' else 'avis_ok' end;
  insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis, avis_par, avis_le, cc, cout, par)
  values (e, nullif(formation,''), t, og, btrim(motif), y, st_, case when og = 'manager' then 'Demandée par le manager' else '' end, case when og = 'manager' then who end,
    case when og = 'manager' then sirh.today() end, sirh.fo_cc(e), c, who) returning id into i;
  perform sirh.audit('Demande de formation', e, t || ' · ' || y);
  if not sirh.seeding() then
    if st_ = 'soumise' then perform sirh.notify(d, 'att', 'validation', 'Demande de formation de ' || sirh.full_name(e) || ' à examiner : ' || t || '.', '#formation') from (select sirh.deciders(e) d) z;
    elsif og = 'manager' then perform sirh.notify(e, 'info', 'demande', sirh.full_name(who) || ' a demandé pour vous la formation « ' || t || ' ».', '#formation'); end if;
  end if;
  return i;
end $$;
-- avis du manager
create or replace function sirh.fo_avis(d bigint, ok boolean, txt text default '') returns void language plpgsql security definer set search_path = sirh as $$
declare x fo_demandes;
begin
  perform sirh.rec_ecrit();
  select * into x from fo_demandes where id = d for update; if x.id is null then raise exception 'Demande introuvable.'; end if;
  if not (sirh.me() in (select sirh.deciders(x.emp)) or sirh.is_staff()) then raise exception 'Seul le manager donne son avis sur cette demande.'; end if;
  if x.statut <> 'soumise' then raise exception 'Cette demande n''attend plus d''avis.'; end if;
  if not ok and char_length(btrim(coalesce(txt,''))) < 10 then raise exception 'Expliquez votre avis défavorable au salarié (10 caractères au moins).'; end if;
  update fo_demandes set statut = case when ok then 'avis_ok' else 'refusee' end, avis = btrim(coalesce(txt,'')), avis_par = sirh.me(), avis_le = sirh.today(),
    decision = case when ok then decision else 'Avis défavorable du manager' end where id = d;
  perform sirh.audit(case when ok then 'Formation : avis favorable' else 'Formation : avis défavorable' end, x.emp, x.titre || coalesce(' · ' || nullif(btrim(txt),''), ''));
  if not sirh.seeding() then
    perform sirh.notify(x.emp, case when ok then 'info' else 'ko' end, 'demande', case when ok then 'Avis favorable de votre manager pour « ' || x.titre || ' » : la demande part aux RH.'
      else 'Avis défavorable de votre manager pour « ' || x.titre || ' » : ' || btrim(txt) end, '#formation');
  end if;
end $$;
-- décision RH : valider (dans le budget du centre de coûts, ou au-delà avec justification), refuser, reporter
create or replace function sirh.fo_decider(d bigint, decision text, txt text default '', report date default null, hors_budget boolean default false) returns jsonb language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare x fo_demandes; f fo_catalogue; bud numeric; eng numeric; reste numeric; hb boolean := false;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into x from fo_demandes where id = d for update; if x.id is null then raise exception 'Demande introuvable.'; end if;
  if x.statut not in ('avis_ok','reportee') then raise exception 'Cette demande n''attend pas de décision RH (%).', sirh.fo_lib(x.statut); end if;
  select * into f from fo_catalogue where code = x.formation;
  if decision not in ('validee','refusee','reportee') then raise exception 'Décision inconnue.'; end if;
  if decision = 'refusee' then
    if f.type = 'reglementaire' then raise exception 'Une formation réglementaire est une obligation de l''employeur : elle peut être reportée, pas refusée.'; end if;
    if char_length(btrim(coalesce(txt,''))) < 10 then raise exception 'Expliquez le refus au salarié (10 caractères au moins).'; end if;
  elsif decision = 'reportee' then
    if report is null or report <= sirh.today() or report > sirh.today() + 400 then raise exception 'Indiquez à quand la demande est reportée (dans les 13 prochains mois).'; end if;
    if f.hab is not null and (sirh.hab_cur(x.emp, f.hab)).expire < report then
      raise exception 'L''habilitation expire avant le % : un report ferait travailler le salarié sans habilitation valide.', sirh.fd(report); end if;
  else
    bud := (select montant from fo_budgets b where b.annee = x.annee and b.cc = x.cc); eng := sirh.fo_engage(x.cc, x.annee); reste := coalesce(bud, 0) - eng;
    if x.cout > reste then
      if f.type = 'reglementaire' then hb := true;  -- obligation de l'employeur : validée même au-delà du budget, et signalée
      elsif not coalesce(hors_budget, false) then
        raise exception 'Budget % % insuffisant : reste % € pour un coût de % €. Validez hors budget avec une justification, reportez ou refusez.', x.cc, x.annee, round(reste), round(x.cout);
      else
        if char_length(btrim(coalesce(txt,''))) < 10 then raise exception 'Justifiez la validation hors budget (10 caractères au moins).'; end if;
        hb := true;
      end if;
    end if;
  end if;
  update fo_demandes set statut = decision, decision = btrim(coalesce(txt,'')), decide_par = sirh.me(), decide_le = sirh.today(), report_au = case when decision = 'reportee' then report end,
    hors_budget = hb where id = d;
  perform sirh.audit(case decision when 'validee' then 'Formation validée' when 'refusee' then 'Formation refusée' else 'Formation reportée' end, x.emp,
    x.titre || ' · ' || round(x.cout) || ' € sur ' || coalesce(x.cc,'—') || case when hb then ' · hors budget' else '' end || coalesce(' · ' || nullif(btrim(txt),''), ''));
  if not sirh.seeding() then
    perform sirh.notify(x.emp, case decision when 'validee' then 'ok' when 'refusee' then 'ko' else 'info' end, 'demande',
      'Formation « ' || x.titre || ' » ' || case decision when 'validee' then 'validée : vous serez convoqué·e à une session.' when 'refusee' then 'refusée : ' || btrim(txt) else 'reportée au ' || sirh.fd(report) || '.' end, '#formation');
  end if;
  return jsonb_build_object('hors_budget', hb, 'reste', reste);
end $$;
-- sessions (RH)
create or replace function sirh.fo_session(id bigint, formation text, debut date, fin date, lieu text, places int, formateur text) returns bigint language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare i bigint := id; n int;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if not exists(select 1 from fo_catalogue c where c.code = formation) then raise exception 'Formation inconnue.'; end if;
  if debut is null or fin is null or fin < debut then raise exception 'Indiquez des dates de début et de fin cohérentes.'; end if;
  if places is null or places < 1 or places > 60 then raise exception 'Nombre de places : de 1 à 60.'; end if;
  if i is null then
    if debut < sirh.today() then raise exception 'Une nouvelle session commence aujourd''hui ou plus tard.'; end if;
    insert into fo_sessions(formation, debut, fin, lieu, places, formateur, par) values (formation, debut, fin, btrim(coalesce(lieu,'')), places, btrim(coalesce(formateur,'')), sirh.me()) returning fo_sessions.id into i;
    perform sirh.audit('Session de formation créée', '', (select titre from fo_catalogue c where c.code = formation) || ' · ' || to_char(debut,'DD/MM/YYYY'));
  else
    if not exists(select 1 from fo_sessions s where s.id = i and s.statut = 'planifiee') then raise exception 'Seule une session planifiée peut être modifiée.'; end if;
    select count(*) into n from fo_inscriptions x where x.session = i and x.statut = 'inscrit';
    if places < n then raise exception '% personnes sont déjà inscrites : gardez au moins % places.', n, n; end if;
    update fo_sessions s set debut = fo_session.debut, fin = fo_session.fin, lieu = btrim(coalesce(fo_session.lieu,'')), places = fo_session.places, formateur = btrim(coalesce(fo_session.formateur,'')) where s.id = i;
    perform sirh.fo_promouvoir(i);
    perform sirh.audit('Session de formation modifiée', '', (select titre from fo_catalogue c where c.code = formation) || ' · ' || to_char(debut,'DD/MM/YYYY'));
  end if;
  return i;
end $$;
-- fait passer la liste d'attente sur les places libres
create or replace function sirh.fo_promouvoir(s bigint) returns int language plpgsql security definer set search_path = sirh as $$
declare libres int; r record; n int := 0; se fo_sessions;
begin
  select * into se from fo_sessions where id = s;
  libres := se.places - (select count(*) from fo_inscriptions where session = s and statut = 'inscrit');
  for r in select id, emp from fo_inscriptions where session = s and statut = 'attente' order by rang, id limit greatest(libres, 0) loop
    update fo_inscriptions set statut = 'inscrit', rang = null where id = r.id; n := n + 1;
    if not sirh.seeding() then perform sirh.notify(r.emp, 'ok', 'demande', 'Une place s''est libérée : vous êtes inscrit·e à « ' || (select titre from fo_catalogue where code = se.formation) || ' » le ' || sirh.fd(se.debut) || '.', '#formation'); end if;
  end loop;
  return n;
end $$;
-- inscrire une demande validée à une session (liste d'attente si complet) ; l'habilitation est marquée « renouvellement planifié »
create or replace function sirh.fo_inscrire(d bigint, s bigint) returns text language plpgsql security definer set search_path = sirh as $$
declare x fo_demandes; se fo_sessions; f fo_catalogue; st_ text; rg int;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into x from fo_demandes where id = d for update; if x.id is null then raise exception 'Demande introuvable.'; end if;
  if x.statut <> 'validee' then raise exception 'Seule une demande validée peut être inscrite à une session (%).', sirh.fo_lib(x.statut); end if;
  select * into se from fo_sessions where id = s; if se.id is null or se.statut <> 'planifiee' then raise exception 'Session introuvable ou close.'; end if;
  if se.formation is distinct from x.formation then raise exception 'Cette session ne correspond pas à la formation demandée.'; end if;
  if se.debut < sirh.today() then raise exception 'La session a déjà commencé.'; end if;
  if exists(select 1 from fo_inscriptions i join fo_sessions z on z.id = i.session where i.emp = x.emp and i.statut = 'inscrit' and z.statut = 'planifiee' and z.debut <= se.fin and z.fin >= se.debut)
    then raise exception 'Le salarié est déjà inscrit à une autre formation sur ces dates.'; end if;
  select * into f from fo_catalogue where code = x.formation;
  if (select count(*) from fo_inscriptions where session = s and statut = 'inscrit') >= se.places then
    st_ := 'attente'; select coalesce(max(rang), 0) + 1 into rg from fo_inscriptions where session = s and statut = 'attente';
  else st_ := 'inscrit'; end if;
  insert into fo_inscriptions(demande, session, emp, statut, rang) values (d, s, x.emp, st_, rg)
    on conflict (demande) do update set session = excluded.session, statut = excluded.statut, rang = excluded.rang, chaud = null, froid = null;
  update fo_demandes set statut = 'inscrite' where id = d;
  if f.hab is not null and st_ = 'inscrit' and sirh.is_wd(se.debut, coalesce((sirh.cfg()->>'pentecote')::boolean, false)) then
    update habilitations set planned = se.debut where id = (sirh.hab_cur(x.emp, f.hab)).id;
  end if;
  perform sirh.audit(case when st_ = 'inscrit' then 'Inscription à une formation' else 'Liste d''attente de formation' end, x.emp, f.titre || ' · ' || to_char(se.debut,'DD/MM/YYYY'));
  if not sirh.seeding() then
    perform sirh.notify(x.emp, 'info', 'demande', case when st_ = 'inscrit' then 'Convocation : « ' || f.titre || ' » du ' || sirh.fd(se.debut) || ' au ' || sirh.fd(se.fin) || coalesce(', ' || nullif(se.lieu,''), '') || '.'
      else 'Session complète : vous êtes en liste d''attente (rang ' || rg || ') pour « ' || f.titre || ' » du ' || sirh.fd(se.debut) || '.' end, '#formation');
    perform sirh.notify(sirh.mgr_of(x.emp), 'info', 'demande', sirh.full_name(x.emp) || ' sera en formation « ' || f.titre || ' » du ' || sirh.fd(se.debut) || ' au ' || sirh.fd(se.fin) || '.', '#formation');
  end if;
  return st_;
end $$;
-- désinscrire (RH) : la demande redevient validée, la liste d'attente avance
create or replace function sirh.fo_desinscrire(i bigint) returns void language plpgsql security definer set search_path = sirh as $$
declare x fo_inscriptions;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into x from fo_inscriptions where id = i for update; if x.id is null or x.statut not in ('inscrit','attente') then raise exception 'Inscription introuvable ou close.'; end if;
  delete from fo_inscriptions where id = i;
  update fo_demandes set statut = 'validee' where id = x.demande;
  update habilitations h set planned = null from fo_demandes d join fo_catalogue c on c.code = d.formation where d.id = x.demande and h.emp = x.emp and h.kind = c.hab and h.planned is not null;
  perform sirh.fo_promouvoir(x.session);
  perform sirh.audit('Désinscription d''une formation', x.emp, (select c.titre from fo_sessions s join fo_catalogue c on c.code = s.formation where s.id = x.session));
end $$;
-- émargement (RH) : présents et absents ; session réalisée ; habilitation renouvelée pour les présents
create or replace function sirh.fo_emarger(s bigint, presents text[]) returns jsonb language plpgsql security definer set search_path = sirh as $$
declare se fo_sessions; f fo_catalogue; r record; np int := 0; na int := 0; nh int := 0;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into se from fo_sessions where id = s for update; if se.id is null or se.statut <> 'planifiee' then raise exception 'Session introuvable ou déjà close.'; end if;
  if se.fin > sirh.today() then raise exception 'L''émargement se fait le dernier jour de la session (le %) ou après.', sirh.fd(se.fin); end if;
  select * into f from fo_catalogue where code = se.formation;
  if exists(select 1 from unnest(coalesce(presents,'{}')) p where p not in (select emp from fo_inscriptions where session = s and statut = 'inscrit')) then raise exception 'Une personne cochée n''est pas inscrite à la session.'; end if;
  for r in select * from fo_inscriptions where session = s and statut = 'inscrit' loop
    if r.emp = any(coalesce(presents,'{}')) then
      update fo_inscriptions set statut = 'present' where id = r.id; update fo_demandes set statut = 'realisee' where id = r.demande; np := np + 1;
      if f.hab is not null then  -- renouvellement : nouvelle ligne, l'ancienne reste dans l'historique
        update habilitations set planned = null where emp = r.emp and kind = f.hab and planned is not null;
        insert into habilitations(emp, kind, label, obtenu, expire)
        values (r.emp, f.hab, coalesce((sirh.hab_cur(r.emp, f.hab)).label, f.titre), se.fin, (se.fin + make_interval(months => coalesce(f.validite, 36)))::date);
        nh := nh + 1;
      end if;
      if not sirh.seeding() then perform sirh.notify(r.emp, 'info', 'demande', 'Formation « ' || f.titre || ' » réalisée : donnez votre avis (évaluation à chaud).', '#formation'); end if;
    else
      update fo_inscriptions set statut = 'absent' where id = r.id; update fo_demandes set statut = 'validee' where id = r.demande; na := na + 1;
      update habilitations h set planned = null where h.emp = r.emp and h.kind = f.hab and h.planned is not null;
    end if;
  end loop;
  update fo_inscriptions set statut = 'annule' where session = s and statut = 'attente';
  update fo_demandes d set statut = 'validee' from fo_inscriptions i where i.session = s and i.statut = 'annule' and d.id = i.demande and d.statut = 'inscrite';
  update fo_sessions set statut = 'realisee' where id = s;
  perform sirh.audit('Émargement de formation', '', f.titre || ' · ' || to_char(se.debut,'DD/MM/YYYY') || ' · ' || np || ' présent(s), ' || na || ' absent(s)' || case when nh > 0 then ' · ' || nh || ' habilitation(s) renouvelée(s)' else '' end);
  return jsonb_build_object('presents', np, 'absents', na, 'habilitations', nh);
end $$;
create or replace function sirh.fo_annuler_session(s bigint, raison text) returns void language plpgsql security definer set search_path = sirh as $$
declare se fo_sessions; r record;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into se from fo_sessions where id = s for update; if se.id is null or se.statut <> 'planifiee' then raise exception 'Session introuvable ou déjà close.'; end if;
  if char_length(btrim(coalesce(raison,''))) < 5 then raise exception 'Indiquez le motif de l''annulation (5 caractères au moins).'; end if;
  for r in select * from fo_inscriptions where session = s and statut in ('inscrit','attente') loop
    update fo_demandes set statut = 'validee' where id = r.demande;
    if not sirh.seeding() then perform sirh.notify(r.emp, 'ko', 'demande', 'Session annulée : « ' || (select titre from fo_catalogue where code = se.formation) || ' » du ' || sirh.fd(se.debut) || '. Votre demande reste validée : vous serez réinscrit·e.', '#formation'); end if;
  end loop;
  update habilitations h set planned = null from fo_inscriptions i, fo_catalogue c where i.session = s and c.code = se.formation and h.emp = i.emp and h.kind = c.hab and h.planned = se.debut;
  delete from fo_inscriptions where session = s;
  update fo_sessions set statut = 'annulee' where id = s;
  perform sirh.audit('Session de formation annulée', '', (select titre from fo_catalogue where code = se.formation) || ' · ' || to_char(se.debut,'DD/MM/YYYY') || ' · ' || btrim(raison));
end $$;
-- évaluations : à chaud par le salarié (après la session), à froid par le manager (60 jours après au plus tôt)
create or replace function sirh.fo_eval(i bigint, kind text, note int, txt text default '') returns void language plpgsql security definer set search_path = sirh as $$
declare x fo_inscriptions; se fo_sessions;
begin
  perform sirh.rec_ecrit();
  select * into x from fo_inscriptions where id = i for update; if x.id is null or x.statut <> 'present' then raise exception 'Seule une formation suivie peut être évaluée.'; end if;
  select * into se from fo_sessions where id = x.session;
  if kind = 'chaud' then
    if not (x.emp = sirh.me() or sirh.is_staff()) then raise exception 'L''évaluation à chaud est donnée par le stagiaire.'; end if;
    if note is null or note not between 1 and 5 then raise exception 'Notez la formation de 1 à 5.'; end if;
    update fo_inscriptions set chaud = jsonb_build_object('note', note, 'txt', left(btrim(coalesce(txt,'')), 600), 'le', sirh.today()) where id = i;
  elsif kind = 'froid' then
    if not (sirh.me() in (select sirh.deciders(x.emp)) or sirh.is_staff()) then raise exception 'L''évaluation à froid est donnée par le manager.'; end if;
    if sirh.today() < se.fin + 60 then raise exception 'L''évaluation à froid se fait au moins 60 jours après la formation (à partir du %).', sirh.fd(se.fin + 60); end if;
    if note is null or note not between 1 and 4 then raise exception 'Choisissez un niveau de mise en pratique (1 à 4).'; end if;
    update fo_inscriptions set froid = jsonb_build_object('note', note, 'txt', left(btrim(coalesce(txt,'')), 600), 'le', sirh.today(), 'par', sirh.me()) where id = i;
  else raise exception 'Évaluation inconnue.'; end if;
  perform sirh.audit(case when kind = 'chaud' then 'Évaluation à chaud' else 'Évaluation à froid' end, x.emp, (select titre from fo_catalogue where code = se.formation) || ' · ' || note || case when kind = 'chaud' then '/5' else '/4' end);
end $$;
-- budget par centre de coûts (RH)
create or replace function sirh.fo_budget(annee int, cc text, montant numeric) returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare o numeric;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if annee not between extract(year from sirh.today())::int and extract(year from sirh.today())::int + 1 then raise exception 'Budget de l''année en cours ou de la suivante.'; end if;
  if not exists(select 1 from centres_couts c where c.code = cc) then raise exception 'Centre de coûts inconnu.'; end if;
  if montant is null or montant < 0 or montant > 2000000 then raise exception 'Montant : de 0 à 2 000 000 €.'; end if;
  if montant < sirh.fo_engage(cc, annee) then raise exception 'Déjà % € engagés sur ce centre : le budget ne peut pas être inférieur.', round(sirh.fo_engage(cc, annee)); end if;
  select b.montant into o from fo_budgets b where b.annee = fo_budget.annee and b.cc = fo_budget.cc;
  insert into fo_budgets(annee, cc, montant, maj_par) values (annee, cc, montant, sirh.me()) on conflict on constraint fo_budgets_pkey do update set montant = excluded.montant, maj = sirh.today(), maj_par = excluded.maj_par;
  perform sirh.audit('Budget formation modifié', '', cc || ' · ' || annee || ' : ' || coalesce(round(o)::text, '—') || ' → ' || round(montant) || ' €');
end $$;
-- catalogue (RH)
create or replace function sirh.fo_catalogue_maj(code text, titre text, domaine text, type text, modalite text, organisme text, heures numeric, cout numeric, hab text, validite int, cpf boolean, actif boolean, descr text)
returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare n boolean;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  code := upper(btrim(coalesce(code,'')));
  if code !~ '^F-[A-Z0-9]{2,10}$' then raise exception 'Code invalide : « F- » suivi de 2 à 10 lettres ou chiffres (ex. F-CACES3).'; end if;
  if char_length(btrim(coalesce(titre,''))) < 5 then raise exception 'Indiquez l''intitulé (5 caractères au moins).'; end if;
  if heures is null or heures <= 0 or heures > 400 then raise exception 'Durée : de 0,5 à 400 heures.'; end if;
  if cout is null or cout < 0 or cout > 20000 then raise exception 'Coût par participant : de 0 à 20 000 €.'; end if;
  if hab is not null and hab <> '' and (validite is null or validite not between 6 and 120) then raise exception 'Une formation qui renouvelle une habilitation indique sa durée de validité (6 à 120 mois).'; end if;
  if hab is not null and hab <> '' and type <> 'reglementaire' then raise exception 'Une formation qui renouvelle une habilitation est réglementaire.'; end if;
  n := not exists(select 1 from fo_catalogue c where c.code = fo_catalogue_maj.code);
  insert into fo_catalogue(code, titre, domaine, type, modalite, organisme, heures, cout, hab, validite, cpf, actif, descr)
  values (code, btrim(titre), domaine, type, modalite, btrim(coalesce(organisme,'Interne')), heures, cout, nullif(hab,''), case when nullif(hab,'') is null then null else validite end, coalesce(cpf,false), coalesce(actif,true), btrim(coalesce(descr,'')))
  on conflict on constraint fo_catalogue_pkey do update set titre = excluded.titre, domaine = excluded.domaine, type = excluded.type, modalite = excluded.modalite, organisme = excluded.organisme,
    heures = excluded.heures, cout = excluded.cout, hab = excluded.hab, validite = excluded.validite, cpf = excluded.cpf, actif = excluded.actif, descr = excluded.descr;
  perform sirh.audit(case when n then 'Formation ajoutée au catalogue' else 'Catalogue de formation modifié' end, '', code || ' · ' || btrim(titre) || case when coalesce(actif,true) then '' else ' (retirée)' end);
end $$;
-- besoins réglementaires : habilitations qui expirent dans les 4 mois (ou expirées) sans demande en cours ; création des demandes (RH)
create or replace function sirh.fo_besoins() returns table(emp text, kind text, label text, expire date, formation text, titre text) language sql stable security definer set search_path = sirh as $$
  select h.emp, h.kind, h.label, h.expire, c.code, c.titre from (select distinct on (emp, kind) * from habilitations order by emp, kind, obtenu desc, id desc) h join employees e on e.id = h.emp and not e.recrue
    join lateral (select * from fo_catalogue c where c.hab = h.kind and c.actif order by c.code limit 1) c on true
  where sirh.is_staff() and h.kind in ('caces','elec','sst') and h.expire <= sirh.today() + 120
    and not exists(select 1 from fo_demandes d where d.emp = h.emp and d.formation = c.code and d.statut in ('soumise','avis_ok','validee','inscrite','reportee'))
  order by h.expire $$;
create or replace function sirh.fo_besoins_creer() returns int language plpgsql security definer set search_path = sirh as $$
declare r record; n int := 0;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  for r in select * from sirh.fo_besoins() loop
    insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, cc, cout, par)
    select r.emp, r.formation, r.titre, 'reglementaire', 'Renouvellement : ' || r.label || ' expire le ' || sirh.fd(r.expire) || '.', extract(year from greatest(sirh.today(), r.expire - 30))::int,
      'avis_ok', sirh.fo_cc(r.emp), c.cout, sirh.me() from fo_catalogue c where c.code = r.formation;
    n := n + 1;
  end loop;
  if n > 0 then perform sirh.audit('Besoins réglementaires de formation', '', n || ' demande' || case when n > 1 then 's' else '' end || ' créée' || case when n > 1 then 's' else '' end); end if;
  return n;
end $$;
-- bilan (RH et direction) : budget par centre, heures et accès à la formation par catégorie, évaluations
create or replace function sirh.fo_bilan(annee int default null) returns jsonb language plpgsql stable security definer set search_path = sirh as $$
#variable_conflict use_variable
declare y int := coalesce(annee, extract(year from sirh.today())::int);
begin
  if not (sirh.is_staff() or sirh.has_role('direction')) then raise exception 'Réservé aux RH et à la direction.'; end if;
  return jsonb_build_object('annee', y,
    'centres', (select coalesce(jsonb_agg(jsonb_build_object('cc', c.code, 'libelle', c.libelle, 'budget', coalesce(b.montant, 0),
        'engage', (select coalesce(sum(cout),0) from fo_demandes d where d.cc = c.code and d.annee = y and d.statut in ('validee','inscrite')),
        'realise', (select coalesce(sum(cout),0) from fo_demandes d where d.cc = c.code and d.annee = y and d.statut = 'realisee'),
        'hors_budget', (select count(*) from fo_demandes d where d.cc = c.code and d.annee = y and d.hors_budget)) order by c.code), '[]')
      from centres_couts c left join fo_budgets b on b.cc = c.code and b.annee = y where c.actif),
    'demandes', (select coalesce(jsonb_object_agg(statut, n), '{}') from (select statut, count(*) n from fo_demandes d where d.annee = y group by 1) z),
    'heures', (select coalesce(sum(c.heures), 0) from fo_inscriptions i join fo_sessions s on s.id = i.session join fo_catalogue c on c.code = s.formation where i.statut = 'present' and extract(year from s.fin) = y),
    'acces', (select coalesce(jsonb_agg(jsonb_build_object('csp', e.csp, 'effectif', e.n, 'formes', coalesce(f.n, 0)) order by e.csp), '[]')
      from (select csp, count(*) n from employees where not recrue group by 1) e
      left join (select x.csp, count(distinct i.emp) n from fo_inscriptions i join fo_sessions s on s.id = i.session join employees x on x.id = i.emp where i.statut = 'present' and extract(year from s.fin) = y group by 1) f on f.csp = e.csp),
    'types', (select coalesce(jsonb_object_agg(t, n), '{}') from (select c.type t, sum(c.heures) n from fo_inscriptions i join fo_sessions s on s.id = i.session join fo_catalogue c on c.code = s.formation where i.statut = 'present' and extract(year from s.fin) = y group by 1) z),
    'chaud', (select round(avg((chaud->>'note')::numeric), 1) from fo_inscriptions where chaud is not null),
    'froid', (select round(avg((froid->>'note')::numeric), 1) from fo_inscriptions where froid is not null),
    'n_chaud', (select count(*) from fo_inscriptions where chaud is not null), 'n_froid', (select count(*) from fo_inscriptions where froid is not null));
end $$;
revoke all on function sirh.fo_demander(text,text,text,int,text,numeric), sirh.fo_avis(bigint,boolean,text), sirh.fo_decider(bigint,text,text,date,boolean), sirh.fo_session(bigint,text,date,date,text,int,text),
  sirh.fo_inscrire(bigint,bigint), sirh.fo_desinscrire(bigint), sirh.fo_emarger(bigint,text[]), sirh.fo_annuler_session(bigint,text), sirh.fo_eval(bigint,text,int,text), sirh.fo_budget(int,text,numeric),
  sirh.fo_catalogue_maj(text,text,text,text,text,text,numeric,numeric,text,int,boolean,boolean,text), sirh.fo_besoins(), sirh.fo_besoins_creer(), sirh.fo_bilan(int) from public, anon;
grant execute on function sirh.fo_demander(text,text,text,int,text,numeric), sirh.fo_avis(bigint,boolean,text), sirh.fo_decider(bigint,text,text,date,boolean), sirh.fo_session(bigint,text,date,date,text,int,text),
  sirh.fo_inscrire(bigint,bigint), sirh.fo_desinscrire(bigint), sirh.fo_emarger(bigint,text[]), sirh.fo_annuler_session(bigint,text), sirh.fo_eval(bigint,text,int,text), sirh.fo_budget(int,text,numeric),
  sirh.fo_catalogue_maj(text,text,text,text,text,text,numeric,numeric,text,int,boolean,boolean,text), sirh.fo_besoins(), sirh.fo_besoins_creer(), sirh.fo_bilan(int) to authenticated;
revoke all on function sirh.fo_cc(text), sirh.fo_engage(text,int), sirh.fo_promouvoir(bigint) from public, anon, authenticated;

-- jeu de démo de la formation, daté par rapport au jour (les habilitations de démo ne sont pas modifiées)
create or replace function sirh.fo_seed() returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare t date := sirh.today(); y int := extract(year from sirh.today())::int; s1 bigint; s2 bigint; s3 bigint; s4 bigint; s5 bigint; s7 bigint; s8 bigint; s9 bigint; s11 bigint; s12 bigint;
  r record; d bigint; e text; k int;
begin
  perform set_config('sirh.seeding', 'on', true);
  delete from fo_inscriptions where true; delete from fo_demandes where true; delete from fo_sessions where true; delete from fo_budgets where true; delete from fo_catalogue where true;
  insert into fo_catalogue(code, titre, domaine, type, modalite, organisme, heures, cout, hab, validite, cpf, descr) values
   ('F-CACES3','CACES R489 catégorie 3 : chariots élévateurs (recyclage)','Sécurité','reglementaire','Présentiel','Organisme certifié',14,650,'caces',60,false,'Théorie et pratique, test CACES en fin de session. Renouvelle le CACES pour 5 ans.'),
   ('F-ELECB0','Habilitation électrique B0-H0V (recyclage)','Sécurité','reglementaire','Présentiel','Organisme certifié',7,320,'elec',36,false,'Recyclage recommandé tous les 3 ans (norme NF C 18-510).'),
   ('F-SST','Sauveteur secouriste du travail : maintien des compétences','Sécurité','reglementaire','Présentiel','Organisme habilité',7,210,'sst',24,false,'Maintien et actualisation des compétences tous les 24 mois.'),
   ('F-GESTES','Gestes et postures : prévention des troubles musculosquelettiques','Sécurité','developpement','Présentiel','Interne',7,0,null,null,false,'Animée par le service prévention, sur le poste de travail.'),
   ('F-MANAG1','Prendre son poste de manager','Management','developpement','Mixte','Cabinet externe',21,1450,null,null,false,'Rôle du manager, délégation, entretiens, animation d''équipe.'),
   ('F-ENTPRO','Conduire l''entretien professionnel','Management','developpement','Distanciel','Interne',3.5,0,null,null,false,'Les obligations légales, la préparation et la conduite de l''entretien.'),
   ('F-FEEDB','Feedback et entretiens difficiles','Management','developpement','Présentiel','Cabinet externe',14,980,null,null,false,''),
   ('F-LEAN','Lean et amélioration continue','Qualité','developpement','Présentiel','Cabinet externe',14,890,null,null,false,'5S, résolution de problèmes, standards au poste.'),
   ('F-ISO','Auditeur interne ISO 9001','Qualité','developpement','Présentiel','Organisme certifié',21,1250,null,null,true,''),
   ('F-EXCEL','Excel : tableaux croisés dynamiques et Power Query','Digital','developpement','Distanciel','Organisme de formation',14,590,null,null,true,''),
   ('F-CYBER','Les bons réflexes en cybersécurité','Digital','developpement','Distanciel','Interne',2,0,null,null,false,'Hameçonnage, mots de passe, données personnelles.'),
   ('F-COLLAB','Outils collaboratifs et travail à distance','Digital','developpement','Distanciel','Interne',3.5,0,null,null,false,''),
   ('F-ANGL','Anglais professionnel (B1 vers B2)','Langues','developpement','Distanciel','Organisme de formation',40,1800,null,null,true,'Cours individuels en visio, certification en fin de parcours.'),
   ('F-NEGO','Négociation commerciale','Métier','developpement','Présentiel','Cabinet externe',14,1100,null,null,false,''),
   ('F-TEMPS','Gestion du temps et des priorités','Efficacité professionnelle','developpement','Présentiel','Organisme de formation',7,450,null,null,false,'');
  -- budgets : année en cours et plan de l'année suivante, selon l'effectif du centre
  insert into fo_budgets(annee, cc, montant, maj_par)
  select y + z.k, c.code, round(greatest(1000, (select count(*) from employees e where not e.recrue and sirh.fo_cc(e.id) = c.code) * (300 + 20 * z.k)), -2), 'S0407'
  from centres_couts c cross join (values (0), (1)) z(k) where c.actif;
  -- sessions passées (réalisées) et à venir
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, statut, par) values ('F-LEAN', t - 130, t - 129, 'Saint-Étienne', 8, 'Cabinet externe', 'realisee', 'S0406') returning id into s1;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, statut, par) values ('F-MANAG1', t - 110, t - 108, 'Lyon', 10, 'Cabinet externe', 'realisee', 'S0406') returning id into s2;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, statut, par) values ('F-EXCEL', t - 95, t - 94, 'À distance', 8, 'Organisme de formation', 'realisee', 'S0406') returning id into s3;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, statut, par) values ('F-GESTES', t - 75, t - 75, 'Valence', 10, 'Service prévention', 'realisee', 'S0406') returning id into s4;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, statut, par) values ('F-CYBER', t - 40, t - 40, 'À distance', 30, 'Direction des systèmes d''information', 'realisee', 'S0406') returning id into s5;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, par) values ('F-CACES3', t + 20, t + 21, 'Valence', 4, 'Organisme certifié', 'S0406') returning id into s7;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, par) values ('F-ELECB0', t + 27, t + 27, 'Saint-Étienne', 10, 'Organisme certifié', 'S0406') returning id into s8;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, par) values ('F-MANAG1', t + 45, t + 47, 'Lyon', 10, 'Cabinet externe', 'S0406') returning id into s9;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, par) values ('F-EXCEL', t + 35, t + 36, 'À distance', 8, 'Organisme de formation', 'S0406') returning id into s11;
  insert into fo_sessions(formation, debut, fin, lieu, places, formateur, par) values ('F-SST', t + 50, t + 50, 'Lyon', 10, 'Organisme habilité', 'S0406') returning id into s12;
  -- participants des sessions passées : demande réalisée, présence, évaluations
  for r in
      select s1 s, id e, 'rh' og, 'Standardiser les postes de la ligne.' m from (select id from employees where dept = 'Qualité' and not recrue order by id limit 6) a
      union all select s2, id, 'manager', 'Nouveau manager : prise de poste.' from (select m.id from employees m where exists(select 1 from employees x where x.manager = m.id) and m.dept in ('Logistique','Production','Commercial') and m.id <> 'S0575' order by m.entree desc limit 5) b
      union all select s3, id, 'salarie', 'Automatiser les tableaux de suivi mensuels.' from (select id from employees where dept in ('Finance','Commercial') and csp in ('Employé','Cadre') and not recrue and not exists(select 1 from employees x where x.manager = employees.id) order by id limit 6) c
      union all select s4, id, 'manager', 'Prévenir les douleurs liées à la manutention.' from (select id from employees where manager = 'S0575' and not recrue order by id) d
      union all select s5, id, 'rh', 'Campagne de sensibilisation annuelle.' from (select id from employees where dept in ('Marketing','RH','Finance') and not recrue order by id limit 14) f
  loop
    insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis, avis_par, avis_le, decide_par, decide_le, cc, cout, cree, par)
    select r.e, se.formation, c.titre, r.og, r.m, y, 'realisee', '', sirh.mgr_of(r.e), se.debut - 40, 'S0406', se.debut - 30, sirh.fo_cc(r.e), c.cout, se.debut - 45, case when r.og = 'salarie' then r.e when r.og = 'manager' then sirh.mgr_of(r.e) else 'S0406' end
    from fo_sessions se join fo_catalogue c on c.code = se.formation where se.id = r.s returning id into d;
    insert into fo_inscriptions(demande, session, emp, statut, chaud, froid, cree)
    select d, r.s, r.e, 'present',
      case when r.e = 'S0172' then null else jsonb_build_object('note', 3 + (abs(hashtext(r.e)) % 3), 'txt', '', 'le', se.fin + 1) end,
      case when se.fin <= t - 100 then jsonb_build_object('note', 2 + (abs(hashtext(r.e || 'f')) % 3), 'txt', '', 'le', se.fin + 75, 'par', sirh.mgr_of(r.e)) end, se.debut - 20
    from fo_sessions se where se.id = r.s;
  end loop;
  -- sessions à venir : CACES (4 places, une personne en liste d'attente), habilitation électrique, management, Excel
  k := 0;
  for r in select h.emp from (select distinct on (emp, kind) * from habilitations order by emp, kind, obtenu desc, id desc) h join employees x on x.id = h.emp and not x.recrue where h.kind = 'caces' and h.expire <= t + 120 order by h.expire limit 5 loop
    k := k + 1;
    insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, decide_par, decide_le, cc, cout, cree, par)
    select r.emp, 'F-CACES3', titre, 'reglementaire', 'Renouvellement du CACES avant expiration.', y + (case when t + 20 > make_date(y, 12, 31) then 1 else 0 end), 'inscrite', 'S0406', t - 10, sirh.fo_cc(r.emp), cout, t - 12, 'S0406' from fo_catalogue where code = 'F-CACES3' returning id into d;
    insert into fo_inscriptions(demande, session, emp, statut, rang, cree) values (d, s7, r.emp, case when k <= 4 then 'inscrit' else 'attente' end, case when k > 4 then 1 end, t - 10);
  end loop;
  for r in select h.emp from (select distinct on (emp, kind) * from habilitations order by emp, kind, obtenu desc, id desc) h join employees x on x.id = h.emp and not x.recrue where h.kind = 'elec' and h.expire <= t + 120 order by h.expire limit 6 loop
    insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, decide_par, decide_le, cc, cout, cree, par)
    select r.emp, 'F-ELECB0', titre, 'reglementaire', 'Recyclage de l''habilitation électrique.', extract(year from t + 27)::int, 'inscrite', 'S0406', t - 8, sirh.fo_cc(r.emp), cout, t - 9, 'S0406' from fo_catalogue where code = 'F-ELECB0' returning id into d;
    insert into fo_inscriptions(demande, session, emp, statut, cree) values (d, s8, r.emp, 'inscrit', t - 8);
  end loop;
  for r in select m.id e from employees m where exists(select 1 from employees x where x.manager = m.id) and not m.recrue and m.entree > t - 400 and m.id <> 'S0575' order by m.id limit 3 loop
    insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis, avis_par, avis_le, decide_par, decide_le, cc, cout, cree, par)
    select r.e, 'F-MANAG1', titre, 'manager', 'Prise de poste de manager dans l''année.', extract(year from t + 45)::int, 'inscrite', 'Demandée par le manager', sirh.mgr_of(r.e), t - 20, 'S0406', t - 15, sirh.fo_cc(r.e), cout, t - 20, sirh.mgr_of(r.e)
    from fo_catalogue where code = 'F-MANAG1' returning id into d;
    insert into fo_inscriptions(demande, session, emp, statut, cree) values (d, s9, r.e, 'inscrit', t - 15);
  end loop;
  -- demandes en cours à chaque étape
  -- a) la salariée de démo demande une formation lean : avis du manager attendu
  insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, cc, cout, cree, par)
  select 'S0172', 'F-LEAN', titre, 'salarie', 'Proposer des améliorations sur le quai de préparation des commandes.', y + 1, 'soumise', sirh.fo_cc('S0172'), cout, t - 3, 'S0172' from fo_catalogue where code = 'F-LEAN';
  -- b) en attente de décision RH : SST demandé par le manager de démo, négociation, et un hors catalogue au-delà du budget du centre Qualité
  e := (select id from employees where manager = 'S0575' and id <> 'S0172' and not recrue order by id desc limit 1);
  insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis, avis_par, avis_le, cc, cout, cree, par)
  select e, 'F-SST', titre, 'manager', 'Il manque un sauveteur secouriste sur l''équipe de l''après-midi.', extract(year from t + 50)::int, 'avis_ok', 'Demandée par le manager', 'S0575', t - 5, sirh.fo_cc(e), cout, t - 5, 'S0575' from fo_catalogue where code = 'F-SST';
  e := (select id from employees where dept = 'Commercial' and csp = 'Cadre' and not recrue and not exists(select 1 from employees x where x.manager = employees.id) order by id desc limit 1);
  insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis, avis_par, avis_le, cc, cout, cree, par)
  select e, 'F-NEGO', titre, 'salarie', 'Renégociation des contrats-cadres avec la grande distribution.', y + 1, 'avis_ok', 'Utile pour les négociations annuelles.', sirh.mgr_of(e), t - 4, sirh.fo_cc(e), cout, t - 8, e from fo_catalogue where code = 'F-NEGO';
  e := (select id from employees where dept = 'Qualité' and not recrue order by id desc limit 1);
  insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis, avis_par, avis_le, cc, cout, cree, par)
  values (e, null, 'Certification Lean Six Sigma Green Belt', 'salarie', 'Piloter les chantiers de réduction des rebuts sur les deux lignes.', y, 'avis_ok', 'Projet aligné avec les objectifs qualité.', sirh.mgr_of(e), t - 2, sirh.fo_cc(e), 3200, t - 6, e);
  -- c) validées, à inscrire ; refusée par le manager ; reportée
  for r in select id e from employees where dept = 'Commercial' and csp = 'Employé' and not recrue order by id limit 2 loop
    insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis_par, avis_le, decide_par, decide_le, cc, cout, cree, par)
    select r.e, 'F-EXCEL', titre, 'salarie', 'Construire mes propres tableaux de suivi des ventes.', y + 1, 'validee', sirh.mgr_of(r.e), t - 12, 'S0406', t - 7, sirh.fo_cc(r.e), cout, t - 14, r.e from fo_catalogue where code = 'F-EXCEL';
  end loop;
  e := (select id from employees where dept = 'Production' and csp = 'Ouvrier' and not recrue order by id limit 1);
  insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis, avis_par, avis_le, decision, cc, cout, cree, par)
  select e, 'F-ANGL', titre, 'salarie', 'Progresser en anglais pour mes voyages.', y + 1, 'refusee', 'Sans lien avec le poste : je vous propose plutôt le CPF pour ce projet personnel.', sirh.mgr_of(e), t - 9, 'Avis défavorable du manager', sirh.fo_cc(e), cout, t - 11, e from fo_catalogue where code = 'F-ANGL';
  e := (select id from employees where dept = 'R&D' and csp = 'Cadre' and not recrue order by id limit 1);
  insert into fo_demandes(emp, formation, titre, origine, motif, annee, statut, avis_par, avis_le, decision, decide_par, decide_le, report_au, cc, cout, cree, par)
  select e, 'F-ISO', titre, 'salarie', 'Participer aux audits internes du site.', y + 1, 'reportee', sirh.mgr_of(e), t - 20, 'Prévu après la certification du site au printemps.', 'S0406', t - 15, t + 120, sirh.fo_cc(e), cout, t - 22, e from fo_catalogue where code = 'F-ISO';
  -- budget de l'année en cours : ajusté à ce qui a été consommé (l'année est bien avancée)
  update fo_budgets b set montant = round(greatest(sirh.fo_engage(b.cc, y) * 1.15 + 500, (select count(*) from employees e where not e.recrue and sirh.fo_cc(e.id) = b.cc) * 40), -2) where b.annee = y;
  perform set_config('sirh.seeding', '', true);
end $$;
revoke all on function sirh.fo_seed() from public, anon, authenticated;
select sirh.fo_seed();
notify pgrst, 'reload schema';

-- =====================================================================
-- 21. Revue des talents : campagne annuelle, évaluation par le manager (performance × potentiel, risque de départ),
--     calibration par les RH et la direction, plan de développement (relié à la formation), postes clés et successeurs.
--     Confidentiel : le salarié ne voit jamais sa case, seulement son plan de développement s'il lui est partagé.
-- =====================================================================
create table if not exists sirh.tal_campagnes(id bigint generated by default as identity primary key, annee int not null unique, libelle text not null,
  statut text not null default 'evaluation' check (statut in ('evaluation','calibration','close')), ouverture date not null default sirh.today(), fin_eval date not null,
  close_le date, par text);
create table if not exists sirh.tal_evals(id bigint generated by default as identity primary key, campagne bigint not null references sirh.tal_campagnes(id) on delete cascade,
  emp text not null references sirh.employees(id) on delete cascade, evaluateur text, perf int check (perf between 1 and 3), pot int check (pot between 1 and 3),
  risque text check (risque in ('faible','moyen','eleve')), impact text check (impact in ('faible','fort')), forces text not null default '', axes text not null default '', motifs text not null default '',
  statut text not null default 'a_faire' check (statut in ('a_faire','soumise','calibree')), soumise_le date,
  perf_cal int check (perf_cal between 1 and 3), pot_cal int check (pot_cal between 1 and 3), cal_comm text not null default '', cal_par text, cal_le date,
  plan jsonb not null default '[]', plan_partage boolean not null default false, plan_maj date, unique (campagne, emp));
create table if not exists sirh.tal_succession(id bigint generated by default as identity primary key, poste text not null, titulaire text references sirh.employees(id) on delete set null,
  criticite text not null default 'haute' check (criticite in ('haute','moyenne')), successeurs jsonb not null default '[]', maj date not null default sirh.today(), par text);
alter table sirh.tal_campagnes enable row level security; alter table sirh.tal_evals enable row level security; alter table sirh.tal_succession enable row level security;
drop policy if exists tc_read on sirh.tal_campagnes; create policy tc_read on sirh.tal_campagnes for select to authenticated using (true);
-- la case n'est lue que par les RH, la direction et le manager direct (pas ses délégués pour les congés) ; jamais par le salarié lui-même
drop policy if exists te_read on sirh.tal_evals;
create policy te_read on sirh.tal_evals for select to authenticated using (emp <> sirh.me() and (sirh.is_staff() or sirh.has_role('direction') or sirh.mgr_of(emp) = sirh.me()));
drop policy if exists ts_read on sirh.tal_succession; create policy ts_read on sirh.tal_succession for select to authenticated using (sirh.is_staff() or sirh.has_role('direction'));
revoke all on sirh.tal_campagnes, sirh.tal_evals, sirh.tal_succession from anon, authenticated;
grant select on sirh.tal_campagnes, sirh.tal_evals, sirh.tal_succession to authenticated;
grant all on sirh.tal_campagnes, sirh.tal_evals, sirh.tal_succession to service_role;

create or replace function sirh.tal_lib(p int, q int) returns text language sql immutable as $$
  select case q * 10 + p when 33 then 'Haut potentiel' when 32 then 'Talent en croissance' when 31 then 'Potentiel à révéler'
    when 23 then 'Performeur à fort impact' when 22 then 'Contributeur clé' when 21 then 'À accompagner'
    when 13 then 'Expert confirmé' when 12 then 'Contributeur solide' when 11 then 'En difficulté' end $$;
create or replace function sirh.tal_cur() returns sirh.tal_campagnes language sql stable security definer set search_path = sirh as $$
  select * from tal_campagnes where statut <> 'close' order by annee desc limit 1 $$;

-- ouvrir une campagne (RH) : une ligne par salarié qui a un manager et au moins 6 mois d'ancienneté
create or replace function sirh.tal_ouvrir(annee int, fin_eval date) returns int language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare c bigint; n int;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if exists(select 1 from tal_campagnes t where t.statut <> 'close') then raise exception 'Une campagne est déjà en cours : clôturez-la d''abord.'; end if;
  if exists(select 1 from tal_campagnes t where t.annee = annee) then raise exception 'La campagne % existe déjà.', annee; end if;
  if annee not between extract(year from sirh.today())::int and extract(year from sirh.today())::int + 1 then raise exception 'Choisissez l''année en cours ou la suivante.'; end if;
  if fin_eval is null or fin_eval < sirh.today() + 7 or fin_eval > sirh.today() + 120 then raise exception 'Laissez aux managers de 1 semaine à 4 mois pour évaluer.'; end if;
  insert into tal_campagnes(annee, libelle, fin_eval, par) values (annee, 'Revue des talents ' || annee, fin_eval, sirh.me()) returning id into c;
  insert into tal_evals(campagne, emp, evaluateur)
  select c, e.id, e.manager from employees e where e.manager is not null and not e.recrue and e.entree <= sirh.today() - 180;
  get diagnostics n = row_count;
  perform sirh.audit('Revue des talents ouverte', '', annee || ' · ' || n || ' salariés à évaluer avant le ' || to_char(fin_eval, 'DD/MM/YYYY'));
  if not sirh.seeding() then
    perform sirh.notify(m, 'att', 'validation', 'Revue des talents ' || annee || ' : évaluez votre équipe avant le ' || sirh.fd(fin_eval) || '.', '#talents') from (select distinct evaluateur m from tal_evals where campagne = c) z;
  end if;
  return n;
end $$;
-- évaluation par le manager (brouillon ou soumission) ; aussi possible en retard, pendant la calibration
create or replace function sirh.tal_evaluer(i bigint, perf int, pot int, risque text, impact text, forces text, axes text, motifs text, soumettre boolean default false) returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare x tal_evals; c tal_campagnes;
begin
  perform sirh.rec_ecrit();
  select * into x from tal_evals t where t.id = i for update; if x.id is null then raise exception 'Évaluation introuvable.'; end if;
  select * into c from tal_campagnes t where t.id = x.campagne;
  if x.emp = sirh.me() then raise exception 'Vous ne pouvez pas vous évaluer vous-même.'; end if;
  if not (sirh.mgr_of(x.emp) = sirh.me() or sirh.is_staff()) then raise exception 'Seul le manager évalue les membres de son équipe.'; end if;
  if c.statut = 'close' then raise exception 'La campagne % est clôturée.', c.annee; end if;
  if x.statut = 'calibree' then raise exception 'Cette évaluation a été calibrée : elle ne se modifie plus.'; end if;
  if x.statut = 'soumise' and c.statut = 'calibration' then raise exception 'La calibration a commencé : l''évaluation soumise ne se modifie plus.'; end if;
  if soumettre then
    if perf is null or pot is null then raise exception 'Choisissez la performance et le potentiel.'; end if;
    if risque is null then raise exception 'Indiquez le risque de départ.'; end if;
    if impact is null then raise exception 'Indiquez l''impact d''un départ.'; end if;
    if char_length(btrim(coalesce(forces,''))) < 10 then raise exception 'Décrivez les points forts (10 caractères au moins).'; end if;
    if char_length(btrim(coalesce(axes,''))) < 10 then raise exception 'Décrivez les axes de progrès (10 caractères au moins).'; end if;
    if (perf in (1,3) or pot = 3) and char_length(btrim(coalesce(motifs,''))) < 20 then
      raise exception 'Une performance insuffisante ou remarquable, ou un fort potentiel, se justifie par des faits (20 caractères au moins).'; end if;
  end if;
  update tal_evals t set perf = tal_evaluer.perf, pot = tal_evaluer.pot, risque = tal_evaluer.risque, impact = tal_evaluer.impact,
    forces = left(btrim(coalesce(tal_evaluer.forces,'')), 800), axes = left(btrim(coalesce(tal_evaluer.axes,'')), 800), motifs = left(btrim(coalesce(tal_evaluer.motifs,'')), 800),
    evaluateur = sirh.me(), statut = case when soumettre then 'soumise' else 'a_faire' end, soumise_le = case when soumettre then sirh.today() end where t.id = i;
  if soumettre then perform sirh.audit('Revue des talents : évaluation soumise', x.emp, 'Campagne ' || c.annee); end if;
end $$;
-- calibration (RH ou direction) : la case retenue, avec un commentaire si elle change
create or replace function sirh.tal_calibrer(i bigint, perf int, pot int, comm text) returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare x tal_evals; c tal_campagnes;
begin
  perform sirh.rec_ecrit(); if not (sirh.is_staff() or sirh.has_role('direction')) then raise exception 'Réservé au comité de calibration (RH et direction).'; end if;
  select * into x from tal_evals t where t.id = i for update; if x.id is null then raise exception 'Évaluation introuvable.'; end if;
  if x.emp = sirh.me() then raise exception 'Vous ne pouvez pas calibrer votre propre évaluation.'; end if;
  select * into c from tal_campagnes t where t.id = x.campagne;
  if c.statut <> 'calibration' then raise exception 'La calibration n''est pas ouverte pour cette campagne.'; end if;
  if x.statut = 'a_faire' then raise exception 'Le manager n''a pas encore soumis cette évaluation.'; end if;
  if perf not between 1 and 3 or pot not between 1 and 3 then raise exception 'Choisissez la performance et le potentiel retenus.'; end if;
  if (perf <> x.perf or pot <> x.pot) and char_length(btrim(coalesce(comm,''))) < 10 then raise exception 'Expliquez pourquoi le comité change la case proposée par le manager (10 caractères au moins).'; end if;
  update tal_evals t set perf_cal = perf, pot_cal = pot, cal_comm = btrim(coalesce(comm,'')), cal_par = sirh.me(), cal_le = sirh.today(), statut = 'calibree' where t.id = i;
  perform sirh.audit('Revue des talents : calibration', x.emp, 'Campagne ' || c.annee || case when perf <> x.perf or pot <> x.pot then ' · case modifiée' else ' · case confirmée' end);
end $$;
-- étapes de la campagne (RH) : évaluation → calibration → clôture
create or replace function sirh.tal_etape(c bigint, statut text) returns jsonb language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare x tal_campagnes; na int; ns int; n int;
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  select * into x from tal_campagnes t where t.id = c for update; if x.id is null then raise exception 'Campagne introuvable.'; end if;
  select count(*) filter (where t.statut = 'a_faire'), count(*) filter (where t.statut = 'soumise') into na, ns from tal_evals t where t.campagne = c;
  if statut = 'calibration' then
    if x.statut <> 'evaluation' then raise exception 'La campagne n''est pas en phase d''évaluation.'; end if;
  elsif statut = 'close' then
    if x.statut <> 'calibration' then raise exception 'Clôturez une campagne après la calibration.'; end if;
    if na > 0 then raise exception '% évaluation% encore à faire : relancez les managers avant de clôturer.', na, case when na > 1 then 's' else '' end; end if;
    -- les évaluations non discutées en comité gardent la case du manager
    update tal_evals t set perf_cal = t.perf, pot_cal = t.pot, statut = 'calibree', cal_comm = 'Case du manager confirmée à la clôture', cal_le = sirh.today() where t.campagne = c and t.statut = 'soumise';
    get diagnostics n = row_count;
  else raise exception 'Étape inconnue.'; end if;
  update tal_campagnes t set statut = tal_etape.statut, close_le = case when tal_etape.statut = 'close' then sirh.today() end where t.id = c;
  perform sirh.audit(case when statut = 'close' then 'Revue des talents clôturée' else 'Revue des talents : calibration ouverte' end, '', x.annee::text || case when na > 0 and statut = 'calibration' then ' · ' || na || ' évaluation(s) en retard' else '' end);
  if not sirh.seeding() and statut = 'calibration' and na > 0 then
    perform sirh.notify(m, 'att', 'validation', 'Revue des talents ' || x.annee || ' : ' || k || ' évaluation' || case when k > 1 then 's' else '' end || ' en retard, attendue' || case when k > 1 then 's' else '' end || ' pour la calibration.', '#talents')
    from (select evaluateur m, count(*) k from tal_evals t where t.campagne = c and t.statut = 'a_faire' group by 1) z;
  end if;
  return jsonb_build_object('a_faire', na, 'confirmees', coalesce(n, 0));
end $$;
-- plan de développement (manager ou RH) ; une action « formation » peut créer la demande de formation correspondante
create or replace function sirh.tal_plan(i bigint, plan jsonb, partage boolean) returns jsonb language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare x tal_evals; a jsonb; out_ jsonb := '[]'; nd int := 0; did bigint; y int := extract(year from sirh.today())::int;
begin
  perform sirh.rec_ecrit();
  select * into x from tal_evals t where t.id = i for update; if x.id is null then raise exception 'Évaluation introuvable.'; end if;
  if x.emp = sirh.me() then raise exception 'Votre plan de développement est préparé par votre manager.'; end if;
  if not (sirh.mgr_of(x.emp) = sirh.me() or sirh.is_staff()) then raise exception 'Seul le manager ou les RH préparent le plan de développement.'; end if;
  if jsonb_typeof(plan) <> 'array' or jsonb_array_length(plan) > 6 then raise exception 'Le plan compte de 0 à 6 actions.'; end if;
  if coalesce(partage, false) and jsonb_array_length(plan) = 0 then raise exception 'Ajoutez au moins une action avant de partager le plan.'; end if;
  for a in select * from jsonb_array_elements(plan) loop
    if coalesce(a->>'type','') not in ('formation','mission','mobilite','mentorat','autre') then raise exception 'Type d''action inconnu.'; end if;
    if char_length(btrim(coalesce(a->>'txt',''))) < 5 then raise exception 'Décrivez chaque action (5 caractères au moins).'; end if;
    if (a->>'echeance') is null or (a->>'echeance')::date < sirh.today() - 400 or (a->>'echeance')::date > sirh.today() + 550 then raise exception 'Chaque action a une échéance dans les 18 prochains mois.'; end if;
    if a->>'type' = 'formation' and coalesce(a->>'formation','') <> '' then
      if not exists(select 1 from fo_catalogue c where c.code = a->>'formation' and c.actif) then raise exception 'Formation inconnue ou retirée du catalogue.'; end if;
      if coalesce((a->>'demander')::boolean, false) and (a->>'demande') is null then
        did := (select d.id from fo_demandes d where d.emp = x.emp and d.formation = a->>'formation' and d.statut in ('soumise','avis_ok','validee','inscrite','reportee') limit 1);
        if did is null then did := sirh.fo_demander(x.emp, a->>'formation', 'Plan de développement : ' || btrim(a->>'txt'), greatest(y, extract(year from (a->>'echeance')::date)::int)); nd := nd + 1; end if;
        a := a || jsonb_build_object('demande', did);
      end if;
    end if;
    out_ := out_ || jsonb_build_array(jsonb_build_object('type', a->>'type', 'txt', left(btrim(a->>'txt'), 300), 'echeance', a->>'echeance', 'formation', nullif(a->>'formation',''),
      'demande', (a->>'demande')::bigint, 'fait', coalesce((a->>'fait')::boolean, false)));
  end loop;
  update tal_evals t set plan = out_, plan_partage = coalesce(partage, false), plan_maj = sirh.today() where t.id = i;
  perform sirh.audit('Plan de développement', x.emp, jsonb_array_length(out_) || ' action(s)' || case when partage then ' · partagé avec le salarié' else '' end || case when nd > 0 then ' · ' || nd || ' demande(s) de formation' else '' end);
  if not sirh.seeding() and partage and not x.plan_partage then perform sirh.notify(x.emp, 'info', 'demande', 'Votre manager a partagé votre plan de développement.', '#formation'); end if;
  return jsonb_build_object('demandes', nd);
end $$;
-- le salarié : son dernier plan partagé, sans la case ni l'évaluation
create or replace function sirh.tal_mon_plan() returns jsonb language sql stable security definer set search_path = sirh as $$
  select jsonb_build_object('annee', c.annee, 'plan', t.plan, 'maj', t.plan_maj, 'manager', sirh.full_name(t.evaluateur))
  from tal_evals t join tal_campagnes c on c.id = t.campagne where t.emp = sirh.me() and t.plan_partage order by c.annee desc limit 1 $$;
-- postes clés et successeurs (RH)
create or replace function sirh.tal_succ_maj(id bigint, poste text, titulaire text, criticite text, successeurs jsonb, suppr boolean default false) returns bigint language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare i bigint := id; s jsonb; seen text[] := '{}';
begin
  perform sirh.rec_ecrit(); if not sirh.is_staff() then raise exception 'Réservé aux RH.'; end if;
  if coalesce(suppr, false) then delete from tal_succession t where t.id = i; perform sirh.audit('Poste clé retiré', '', coalesce(poste,'')); return i; end if;
  if char_length(btrim(coalesce(poste,''))) < 3 then raise exception 'Indiquez l''intitulé du poste clé.'; end if;
  if titulaire is not null and not exists(select 1 from employees e where e.id = titulaire) then raise exception 'Titulaire introuvable.'; end if;
  if criticite not in ('haute','moyenne') then raise exception 'Criticité : haute ou moyenne.'; end if;
  if jsonb_typeof(successeurs) <> 'array' or jsonb_array_length(successeurs) > 4 then raise exception 'De 0 à 4 successeurs.'; end if;
  for s in select * from jsonb_array_elements(successeurs) loop
    if not exists(select 1 from employees e where e.id = s->>'emp' and not e.recrue) then raise exception 'Successeur introuvable.'; end if;
    if s->>'emp' = titulaire then raise exception 'Le titulaire ne peut pas être son propre successeur.'; end if;
    if s->>'emp' = any(seen) then raise exception 'Un successeur est cité deux fois.'; end if; seen := seen || (s->>'emp');
    if coalesce(s->>'delai','') not in ('pret','1-2 ans','3 ans') then raise exception 'Délai de préparation : prêt maintenant, 1 à 2 ans ou 3 ans et plus.'; end if;
  end loop;
  if i is null then insert into tal_succession(poste, titulaire, criticite, successeurs, par) values (btrim(poste), titulaire, criticite, successeurs, sirh.me()) returning tal_succession.id into i;
  else update tal_succession t set poste = btrim(tal_succ_maj.poste), titulaire = tal_succ_maj.titulaire, criticite = tal_succ_maj.criticite, successeurs = tal_succ_maj.successeurs, maj = sirh.today(), par = sirh.me() where t.id = i;
    if not found then raise exception 'Poste clé introuvable.'; end if; end if;
  perform sirh.audit('Plan de succession', coalesce(titulaire,''), btrim(poste) || ' · ' || jsonb_array_length(successeurs) || ' successeur(s)');
  return i;
end $$;
-- bilan (RH et direction)
create or replace function sirh.tal_bilan(c bigint) returns jsonb language plpgsql stable security definer set search_path = sirh as $$
declare x tal_campagnes;
begin
  if not (sirh.is_staff() or sirh.has_role('direction')) then raise exception 'Réservé aux RH et à la direction.'; end if;
  select * into x from tal_campagnes where id = c;
  return jsonb_build_object('annee', x.annee, 'statut', x.statut,
    'total', (select count(*) from tal_evals where campagne = c), 'soumises', (select count(*) from tal_evals where campagne = c and statut <> 'a_faire'),
    'calibrees', (select count(*) from tal_evals where campagne = c and statut = 'calibree'),
    'modifiees', (select count(*) from tal_evals where campagne = c and statut = 'calibree' and (perf_cal, pot_cal) is distinct from (perf, pot)),
    'retards', (select coalesce(jsonb_agg(jsonb_build_object('m', m, 'n', n) order by n desc), '[]') from (select evaluateur m, count(*) n from tal_evals where campagne = c and statut = 'a_faire' group by 1) z),
    'talents_a_risque', (select count(*) from tal_evals where campagne = c and coalesce(pot_cal, pot) = 3 and coalesce(perf_cal, perf) >= 2 and risque = 'eleve'),
    'plans', (select count(*) from tal_evals where campagne = c and jsonb_array_length(plan) > 0), 'plans_partages', (select count(*) from tal_evals where campagne = c and plan_partage),
    'postes', (select count(*) from tal_succession), 'postes_sans_pret', (select count(*) from tal_succession s where not exists(select 1 from jsonb_array_elements(s.successeurs) z where z->>'delai' = 'pret')));
end $$;
revoke all on function sirh.tal_ouvrir(int,date), sirh.tal_evaluer(bigint,int,int,text,text,text,text,text,boolean), sirh.tal_calibrer(bigint,int,int,text), sirh.tal_etape(bigint,text),
  sirh.tal_plan(bigint,jsonb,boolean), sirh.tal_mon_plan(), sirh.tal_succ_maj(bigint,text,text,text,jsonb,boolean), sirh.tal_bilan(bigint) from public, anon;
grant execute on function sirh.tal_ouvrir(int,date), sirh.tal_evaluer(bigint,int,int,text,text,text,text,text,boolean), sirh.tal_calibrer(bigint,int,int,text), sirh.tal_etape(bigint,text),
  sirh.tal_plan(bigint,jsonb,boolean), sirh.tal_mon_plan(), sirh.tal_succ_maj(bigint,text,text,text,jsonb,boolean), sirh.tal_bilan(bigint) to authenticated;
revoke all on function sirh.tal_cur() from public, anon, authenticated;

-- jeu de démo : campagne de l'an dernier clôturée, campagne de l'année en calibration (l'équipe du manager de démo reste à évaluer), postes clés
create or replace function sirh.tal_seed() returns void language plpgsql security definer set search_path = sirh as $$
#variable_conflict use_variable
declare t date := sirh.today(); y int := extract(year from sirh.today())::int; c0 bigint; c1 bigint; r record; h int; p int; q int; pl jsonb; m text; k int := 0;
begin
  perform set_config('sirh.seeding', 'on', true);
  delete from tal_succession where true; delete from tal_evals where true; delete from tal_campagnes where true;
  insert into tal_campagnes(annee, libelle, statut, ouverture, fin_eval, close_le, par) values (y - 1, 'Revue des talents ' || (y - 1), 'close', t - 400, t - 350, t - 310, 'S0406') returning id into c0;
  insert into tal_campagnes(annee, libelle, statut, ouverture, fin_eval, par) values (y, 'Revue des talents ' || y, 'calibration', t - 50, t - 8, 'S0406') returning id into c1;
  for r in select e.id, e.manager, e.csp, e.entree, e.dept from employees e where e.manager is not null and not e.recrue and e.entree <= t - 180 order by e.id loop
    h := abs(hashtext(r.id || 'tal'));
    p := case when h % 100 < 14 then 1 when h % 100 < 80 then 2 else 3 end;
    q := case when (h / 100) % 100 < 45 then 1 when (h / 100) % 100 < 85 then 2 else 3 end;
    -- campagne précédente (clôturée) : case calibrée, plans pour une partie des salariés
    if r.entree <= t - 545 then
      pl := case when (h / 10000) % 4 = 0 or r.id = 'S0172' then jsonb_build_array(
          jsonb_build_object('type', 'formation', 'txt', 'Renforcer la sécurité au poste', 'echeance', t - 75, 'formation', 'F-GESTES', 'demande', null, 'fait', true),
          jsonb_build_object('type', case when q >= 2 then 'mission' else 'mentorat' end, 'txt', case when q >= 2 then 'Référent·e de l''équipe sur un nouveau process' else 'Binôme avec un·e collègue expérimenté·e' end, 'echeance', t + 60, 'formation', null, 'demande', null, 'fait', false))
        else '[]'::jsonb end;
      insert into tal_evals(campagne, emp, evaluateur, perf, pot, risque, impact, forces, axes, motifs, statut, soumise_le, perf_cal, pot_cal, cal_comm, cal_par, cal_le, plan, plan_partage, plan_maj)
      values (c0, r.id, r.manager, greatest(1, least(3, p + case when h % 7 = 0 then -1 else 0 end)), greatest(1, q - case when h % 9 = 0 then 1 else 0 end),
        case when h % 10 < 6 then 'faible' when h % 10 < 9 then 'moyen' else 'eleve' end, case when q = 3 or r.csp = 'Cadre' then 'fort' else 'faible' end,
        'Fiable et impliqué·e dans l''équipe.', 'Prendre davantage d''initiatives.', '', 'calibree', t - 360,
        greatest(1, least(3, p + case when h % 7 = 0 then -1 else 0 end)), greatest(1, q - case when h % 9 = 0 then 1 else 0 end), 'Case du manager confirmée à la clôture', 'S0406', t - 320,
        pl, jsonb_array_length(pl) > 0, t - 330);
    end if;
    -- campagne de l'année : l'équipe du manager de démo reste à évaluer ; un tiers des autres est déjà calibré
    if r.manager = 'S0575' then
      insert into tal_evals(campagne, emp, evaluateur) values (c1, r.id, r.manager);
    else
      insert into tal_evals(campagne, emp, evaluateur, perf, pot, risque, impact, forces, axes, motifs, statut, soumise_le, perf_cal, pot_cal, cal_comm, cal_par, cal_le, plan, plan_partage, plan_maj)
      values (c1, r.id, r.manager, p, q, case when h % 10 < 6 then 'faible' when h % 10 < 9 then 'moyen' else 'eleve' end, case when q = 3 or r.csp = 'Cadre' then 'fort' else 'faible' end,
        (array['Rigueur et fiabilité reconnues par l''équipe.','Très bonne relation avec les clients internes.','Force de proposition sur l''organisation du travail.','Maîtrise technique solide du poste.'])[1 + h % 4],
        (array['Gagner en autonomie sur les priorités.','Développer la transmission aux nouveaux arrivants.','Prendre la parole en réunion d''équipe.','Mieux anticiper la charge de travail.'])[1 + (h / 7) % 4],
        case when p in (1,3) or q = 3 then (array['Objectifs de l''année dépassés, reconnue par ses pairs et ses clients internes.','Résultats en retrait sur deux trimestres malgré un accompagnement.','A pris en charge le projet d''amélioration du site avec succès.'])[1 + h % 3] else '' end,
        case when r.dept in ('Production','Qualité','Finance') then 'calibree' else 'soumise' end, t - 10 - h % 20,
        case when r.dept in ('Production','Qualité','Finance') then greatest(1, least(3, p + case when h % 11 = 0 then -1 when h % 13 = 0 then 1 else 0 end)) end,
        case when r.dept in ('Production','Qualité','Finance') then q end,
        case when r.dept in ('Production','Qualité','Finance') and (h % 11 = 0 or h % 13 = 0) then 'Comité : résultats revus au regard des objectifs de l''équipe.' else '' end,
        case when r.dept in ('Production','Qualité','Finance') then 'S0406' end, case when r.dept in ('Production','Qualité','Finance') then t - 3 end,
        case when q = 3 then jsonb_build_array(jsonb_build_object('type','mobilite','txt','Préparer une évolution vers un poste à responsabilité','echeance', t + 240,'formation',null,'demande',null,'fait',false)) else '[]'::jsonb end,
        false, case when q = 3 then t - 5 end);
    end if;
  end loop;
  -- postes clés : direction générale et managers des plus grandes équipes ; successeurs pris dans leur équipe
  for r in select m.id, m.poste, m.dept, m.site, (select count(*) from employees x where x.manager = m.id) n from employees m
           where exists(select 1 from employees x where x.manager = m.id) and not m.recrue and m.poste not ilike 'assistant%' order by n desc, m.id limit 12 loop
    k := k + 1;
    insert into tal_succession(poste, titulaire, criticite, successeurs, par)
    select r.poste || ' · ' || case when r.poste ilike 'direct%' then r.dept else r.site end, r.id, case when r.poste ilike 'direct%' then 'haute' else 'moyenne' end,
      coalesce((select jsonb_agg(jsonb_build_object('emp', z.emp, 'delai', case when z.rk = 1 and k % 3 <> 0 then 'pret' when z.rk <= 2 then '1-2 ans' else '3 ans' end) order by z.rk)
        from (select t2.emp, row_number() over (order by coalesce(t2.pot_cal, t2.pot) desc nulls last, coalesce(t2.perf_cal, t2.perf) desc nulls last, t2.emp) rk
              from tal_evals t2 join employees e on e.id = t2.emp where t2.campagne = c1 and e.manager = r.id and coalesce(t2.pot_cal, t2.pot) >= 2) z where z.rk <= case when k % 4 = 0 then 0 else 1 + k % 3 end), '[]'::jsonb), 'S0406';
  end loop;
  perform set_config('sirh.seeding', '', true);
end $$;
revoke all on function sirh.tal_seed() from public, anon, authenticated;
select sirh.tal_seed();
notify pgrst, 'reload schema';
