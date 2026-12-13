"""Jeu de données de démo Silvarô SIRH, calculé par rapport à la date du jour (fuseau Europe/Paris).
Portage fidèle de l'ancien seed() du site. Lit les salariés dans la base, ne contient aucune donnée personnelle."""
import datetime as dt
from zoneinfo import ZoneInfo

PERSONAS = {"salarie": "S0172", "manager": "S0575", "rh": "S0406", "direction": "S0445"}
OTHERS = ["S0677", "S0196", "S0616", "S0116", "S0374", "S0074", "S0049", "S0553", "S0114", "S0723", "S0581", "S0664", "S0230", "S0341"]
MO = ["janv.", "févr.", "mars", "avr.", "mai", "juin", "juil.", "août", "sept.", "oct.", "nov.", "déc."]
TYPES = {"CP": "Congés payés", "RTT": "RTT", "TT": "Télétravail", "EM": "Enfant malade", "FOR": "Formation", "MAL": "Arrêt maladie"}
SITE_JOBS = ["Production", "Logistique"]
CFG = {"rttCadre": 10, "rttAM": 6}

def today_paris(): return dt.datetime.now(ZoneInfo("Europe/Paris")).date()
D = dt.date.fromisoformat
S = lambda d: d.isoformat()
def add_d(s, n): return S(D(s) + dt.timedelta(n))
def fd(s): d = D(s); return f"{d.day} {MO[d.month - 1]} {d.year}"
def num(x, dec=2):
    v = round(float(x), dec)
    t = (f"{v:.{dec}f}".rstrip("0").rstrip(".")) if dec else str(int(round(v)))
    return t.replace(".", ",")

def easter(y):
    a, b, c = y % 19, y // 100, y % 100; d, e = b // 4, b % 4; f = (b + 8) // 25; g = (b - f + 1) // 3
    h = (19 * a + b - d - g + 15) % 30; i, k = c // 4, c % 4; l = (32 + 2 * e + 2 * i - h - k) % 7; m = (a + 11 * h + 22 * l) // 451
    mo = (h + l - 7 * m + 114) // 31; da = (h + l - 7 * m + 114) % 31 + 1; return dt.date(y, mo, da)
_HC = {}
def holidays(y):
    if y in _HC: return _HC[y]
    e = easter(y); m = {f"{y}-{md}" for md in ["01-01", "05-01", "05-08", "07-14", "08-15", "11-01", "11-11", "12-25"]}
    m |= {S(e + dt.timedelta(1)), S(e + dt.timedelta(39)), S(e + dt.timedelta(50))}
    _HC[y] = m; return m
def is_wd(s): d = D(s); return d.weekday() < 5 and s not in holidays(d.year)
def count_days(a, b, pm=False, am=False):
    n, d = 0, D(a)
    while S(d) <= b:
        if is_wd(S(d)): n += 1
        d += dt.timedelta(1)
    if pm and is_wd(a): n -= .5
    if am and is_wd(b): n -= .5
    return n
def add_wd(s, n):
    d = D(s)
    while n > 0:
        d += dt.timedelta(1)
        if is_wd(S(d)): n -= 1
    return S(d)
def span_wd(s, n):
    d = D(s)
    while not is_wd(S(d)): d += dt.timedelta(1)
    st = e = S(d); n -= 1
    while n > 0:
        d += dt.timedelta(1)
        if is_wd(S(d)): e = S(d); n -= 1
    return st, e
def monday(s): d = D(s); return S(d - dt.timedelta(d.weekday()))
def rtt_right(p): return CFG["rttCadre"] if p["csp"] == "Cadre" else CFG["rttAM"] if p["csp"] == "Agent de maîtrise" else 0
def eligible(p, t):
    if t == "RTT": return rtt_right(p) > 0
    if t == "TT": return p["dept"] not in SITE_JOBS
    if t == "MAL": return False
    return True
hs_eligible = lambda p: p["csp"] != "Cadre"
def per_txt(r): return TYPES[r["type"]] + " " + ("le " + fd(r["debut"]) if r["debut"] == r["fin"] else "du " + fd(r["debut"]) + " au " + fd(r["fin"])) + " · " + num(r["nb"]) + " j"
def hs_txt(x): return num(x["h"]) + " h le " + fd(x["date"]) + " · " + x["motif"]

def build(P, today=None):
    """P : liste des salariés triée par matricule (id, manager, dept, site, csp, nom…)."""
    today = S(today or today_paris()); by = {p["id"]: p for p in P}; pers = set(PERSONAS.values())
    rs = []; ctr = {"id": 1, "r": 11}
    def rand(): ctr["r"] = ctr["r"] * 16807 % 2147483647; return ctr["r"] / 2147483647
    def add(emp, start, ln, statut, **ex):
        a, b = span_wd(start, ln); o = {"id": ctr["id"], "type": "CP", "emp": emp, "debut": a, "fin": b, "pm": False, "am": False,
            "nb": count_days(a, b, ex.get("pm"), ex.get("am")), "comment": "", "statut": statut, "cree": add_d(a, -20), "par": "", "motif": "", "past": False}
        o.update(ex); ctr["id"] += 1
        if o["cree"] >= today: o["cree"] = add_d(today, -1 - (o["id"] % 3))
        rs.append(o)
    sa, ma, rh = PERSONAS["salarie"], PERSONAS["manager"], PERSONAS["rh"]
    team = [p["id"] for p in P if p["manager"] == ma and p["id"] != sa]
    t_of = lambda i: [q for q in P if q["manager"] == i]
    lead = next((p for p in P if p["manager"] == by[ma]["manager"] and p["id"] != ma and p["nom"] == "Renaud"), None) or \
        next(p for p in P if p["manager"] == by[ma]["manager"] and p["id"] != ma and t_of(p["id"]))
    t1, t2 = (team[1] if len(team) > 1 else team[0]), (team[2] if len(team) > 2 else team[0])
    add(sa, add_d(today, -130), 10, "Validée", past=True, comment="Vacances d'été", par=ma)
    add(sa, add_wd(today, 15), 3, "Validée", comment="Fêtes de fin d'année", par=ma)
    # chevauche les congés validés de la salariée : l'équipe n'aurait plus aucun cariste habilité (démo de la couverture des postes critiques)
    add(team[0], add_wd(today, 13), 5, "En attente", comment="Séjour en famille", cree=add_d(today, -2))
    add(t1, add_wd(today, 20), 1, "En attente", pm=True, cree=add_d(today, -1))
    add(t2, add_wd(today, 10), 2, "En attente", cree=today)
    add(t1, add_wd(today, 4), 2, "Validée", par=ma)
    add(team[0], add_d(today, -40), 1, "Refusée", past=True, par=ma, motif="Inventaire annuel ce jour-là, toute l'équipe est mobilisée.")
    add(ma, add_wd(today, 25), 4, "En attente", comment="Congé de février")
    add(ma, add_d(today, -60), 1, "Validée", type="RTT", past=True, par=by[ma]["manager"])
    if is_wd(today): add(t2, today, 1, "Validée", type="EM", par=ma, comment="Enfant fiévreux")
    else:  # le week-end, l'absence « Enfant malade » va du dernier jour ouvré au suivant, pour qu'un collègue soit absent « aujourd'hui »
        pv = today
        while not is_wd(pv): pv = add_d(pv, -1)
        add(t2, pv, 2, "Validée", type="EM", par=ma, comment="Enfant fiévreux")
    add(rh, add_wd(today, 2), 1, "Validée", type="TT", par=by[rh]["manager"])
    add(rh, add_wd(today, 9), 1, "En attente", type="TT")
    lt = [p["id"] for p in t_of(lead["id"])]
    add(lt[0], add_wd(today, 6), 3, "En attente", comment="Mariage d'un proche", cree=add_d(today, -3))
    add(lt[1] if len(lt) > 1 else lt[0], add_wd(today, 12), 2, "En attente", type="FOR", comment="Formation CACES R489", cree=add_d(today, -1))
    for e in OTHERS:
        s = ["En attente", "Validée", "Validée", "Refusée", "Annulée"][int(rand() * 5)]; off = int(rand() * 50) - 10
        start = add_d(today, off * 3) if off < 0 else add_wd(today, off)
        if start < today and s == "En attente": s = "Validée"
        pe = by[e]; el = [t for t in ["CP", "CP", "CP", "RTT", "TT", "FOR"] if eligible(pe, t)]; i = int(rand() * 4); ty = el[i] if i < len(el) else "CP"
        add(e, start, 1 if ty == "TT" else 1 + int(rand() * 6), s, type=ty, past=start < today, par=pe["manager"] if s in ("Validée", "Refusée") else "",
            motif="Période de forte activité, merci de proposer d'autres dates." if s == "Refusée" else "")
    sick = [p for p in P if p["id"] not in pers]; sick = [p for i, p in enumerate(sick) if i % 37 == 5][:9]
    for i, p in enumerate(sick): add(p["id"], add_d(today, -(i * 2)), 2 + i % 5, "Validée", type="MAL", par=rh, comment="Arrêt de travail reçu")
    hs = []; hid = [1]
    def hadd(emp, date, h, statut, motif):
        hs.append({"id": hid[0], "emp": emp, "date": date, "h": h, "motif": motif, "statut": statut, "par": "" if statut == "En attente" else by[emp]["manager"], "cree": date, "mot": ""}); hid[0] += 1
    def thu(k): return add_d(monday(today), -7 * k + 3)
    hadd(sa, thu(1), 2, "Validée", "Réception d'un conteneur en retard"); hadd(sa, thu(2), 3, "Validée", "Inventaire tournant")
    hadd(sa, thu(4), 1.5, "Validée", "Préparation d'une commande urgente"); hadd(sa, add_d(today, -1), 2.5, "En attente", "Pic de commandes avant les fêtes")
    hadd(team[0], thu(1), 4, "Validée", "Inventaire tournant"); hadd(t1, add_d(today, -2), 3, "En attente", "Déchargement tardif")
    hadd(lt[0], add_d(today, -1), 2, "En attente", "Remplacement d'un collègue absent")
    hp = [p for p in P if hs_eligible(p) and p["dept"] in ("Production", "Logistique") and p["id"] not in pers]; hp = [p for i, p in enumerate(hp) if i % 6 == 1][:28]
    y = D(today).year
    for i, p in enumerate(hp):
        target = 185 + i * 12 if i < 3 else 10 + int(rand() * 90); tot, k = 0, 1
        while tot < target:
            d = thu(k)
            if int(d[:4]) < y: break
            h = min(target - tot, 5 + (k % 3) if i < 3 else 2 + (k % 4)); hadd(p["id"], d, h, "Validée", "Surcroît d'activité" if k % 2 else "Remplacement d'un collègue absent"); tot += h; k += 1
    dels = [{"id": 1, "from_emp": lead["id"], "to_emp": ma, "debut": add_d(today, -1), "fin": add_wd(today, 10), "cree": add_d(today, -2), "rev": False}]
    dr = next((q for q in P if q["site"] == "Lyon" and q["dept"] == "Commercial"), P[5])
    dreqs = [{"id": 1, "emp": dr["id"], "t": "Attestation employeur", "cree": add_d(today, -1), "statut": "En attente"}]
    # journal
    L = []
    for r in rs:
        h = 9 + r["id"] % 8; mm = f"{r['id'] * 7 % 60:02d}"
        if r["type"] == "MAL": L.append({"ts": f"{r['cree']}T{h:02d}:{mm}", "actor": r["par"], "act": "Arrêt maladie saisi", "target": r["emp"], "detail": per_txt(r)}); continue
        L.append({"ts": f"{r['cree']}T{h:02d}:{mm}", "actor": r["emp"], "act": "Demande créée", "target": r["emp"], "detail": per_txt(r)})
        if r["statut"] != "En attente":
            d = add_d(r["cree"], 1) if add_d(r["cree"], 1) < today else r["cree"]
            L.append({"ts": f"{d}T{h + 1:02d}:{mm}", "actor": r["emp"] if r["statut"] == "Annulée" else r["par"], "act": "Demande " + r["statut"].lower(), "target": r["emp"],
                      "detail": per_txt(r) + (" · motif : " + r["motif"] if r["motif"] else "")})
    for x in hs:
        if x["emp"] == sa or x["statut"] == "En attente":
            L.append({"ts": f"{x['cree']}T18:{10 + x['id'] % 40}", "actor": x["emp"], "act": "Heures sup. déclarées", "target": x["emp"], "detail": hs_txt(x)})
            if x["statut"] != "En attente": L.append({"ts": f"{x['cree']}T19:{10 + x['id'] % 40}", "actor": x["par"], "act": "Heures sup. validées", "target": x["emp"], "detail": hs_txt(x)})
    for d in dels: L.append({"ts": d["cree"] + "T08:45", "actor": d["from_emp"], "act": "Délégation créée", "target": d["to_emp"], "detail": "Validations déléguées du " + fd(d["debut"]) + " au " + fd(d["fin"])})
    L.sort(key=lambda x: x["ts"])
    habs, ents = build_habs(P, today, caces_yes={sa, team[0]}, caces_no={t2}, sst_yes={sa, t2})
    return {"date": today, "absences": rs, "heures_sup": hs, "delegations": dels, "doc_requests": dreqs, "audit_log": L, "habilitations": habs, "entretiens": ents}


# ---------- habilitations, visites médicales et entretiens professionnels ----------
VALID = {"caces": 5, "elec": 3, "sst": 2, "vm": 5}
LABEL = {"caces": "CACES R489 catégorie 3", "elec": "Habilitation électrique B0-H0V", "sst": "Sauveteur secouriste du travail (SST)", "vm": "Visite médicale : attestation de suivi"}
def add_y(s, n):
    d = D(s)
    try: return S(d.replace(year=d.year + n))
    except ValueError: return S(d.replace(year=d.year + n, day=28))
def build_habs(P, today, caces_yes=(), caces_no=(), sst_yes=()):
    """Habilitations à jour (une ligne par titre en cours) et historique des entretiens professionnels, déterministes par matricule."""
    import zlib
    habs, ents = [], []; hid, eid = [1], [1]
    def hh(p, salt=""): return zlib.crc32((p["id"] + salt).encode())
    def hab(p, kind, off):
        ent = p.get("entree") or add_y(today, -3); exp = add_d(today, off); ob = max(ent, add_y(exp, -VALID[kind]))
        if ob >= exp or ob > today: ob = min(ent, today); exp = max(exp, add_d(ob, 30))
        if D(exp) > D(add_y(ob, VALID[kind])): exp = add_y(ob, VALID[kind])
        habs.append({"id": hid[0], "emp": p["id"], "kind": kind, "label": LABEL[kind], "obtenu": ob, "expire": exp, "planned": None, "par": "", "cree": ob}); hid[0] += 1
    sal = PERSONAS["salarie"]
    for p in P:
        if not p.get("entree") or p["entree"] > today: continue
        h = hh(p); poste = p.get("poste") or ""; ouvrier = p.get("csp") != "Cadre"
        hab(p, "vm", (h * 7) % 1800 - 12)
        if p["dept"] == "Logistique" and ouvrier and p["id"] not in caces_no and (p["id"] in caces_yes or poste == "Cariste" or h % 2 == 0):
            hab(p, "caces", 45 if p["id"] == sal else h % 1100 - 20)
        if p["dept"] == "Production" and ouvrier and h % 5 != 0:
            hab(p, "elec", hh(p, "e") % 1000 - 15)
        if p["id"] in sst_yes or h % 7 == 2:
            hab(p, "sst", (h * 3) % 700 + 20)
        # entretien professionnel tous les 2 ans depuis l'entrée, bilan récapitulatif tous les 6 ans
        k = 1; mine = []
        while add_y(p["entree"], 2 * k) <= today:
            due = add_y(p["entree"], 2 * k); last = add_y(p["entree"], 2 * (k + 1)) > today
            if not (last and hh(p, "ep") % 70 == 1):
                dd = add_d(due, -(hh(p, str(k)) % 40))
                mine.append(("EP", dd))
                if (2 * k) % 6 == 0 and not (last and hh(p, "bi") % 50 == 4): mine.append(("BILAN", dd))
            k += 1
        for kind in ("EP", "BILAN"):   # on ne garde que le dernier de chaque sorte : il suffit pour calculer l'échéance suivante
            dd = max((d for kd, d in mine if kd == kind), default=None)
            if dd: ents.append({"id": eid[0], "emp": p["id"], "kind": kind, "date": dd, "planned": None, "par": "", "cree": dd}); eid[0] += 1
        nxt = add_y(p["entree"], 2 * k)
        if D(nxt) <= D(today) + dt.timedelta(75) and hh(p, "pl") % 3 == 0:
            ents.append({"id": eid[0], "emp": p["id"], "kind": "EP", "date": None, "planned": add_wd(add_d(nxt, -8), 1) if add_d(nxt, -7) > today else add_wd(today, 8), "par": "", "cree": today}); eid[0] += 1
    return habs, ents
