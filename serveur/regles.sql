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
  if act not in ('Déconnexion','Consultation de fiche','Document téléchargé','Vue en tant que','Validation malgré une sous-couverture','Question à l''assistant RH','Coffre-fort ouvert') then raise exception 'Événement non autorisé.'; end if;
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
  if to_regclass('sirh.notifs') is not null then perform sirh.notifs_seed(); end if;
  if to_regclass('sirh.humeur') is not null then perform sirh.humeur_seed(); end if;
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
