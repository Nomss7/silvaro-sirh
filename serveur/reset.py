"""Remise à zéro nocturne : recalcule le jeu de démo pour la date du jour et l'applique.
Variables d'environnement (serveur) : SUPABASE_URL, SUPABASE_SERVICE_KEY. Sur le Mac : .supabase-secrets.json."""
import json, os, ssl, sys, urllib.request
H = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, H)
import demo
URL = os.environ.get("SUPABASE_URL"); KEY = os.environ.get("SUPABASE_SERVICE_KEY")
if not URL:
    sec = json.load(open(os.path.join(H, "..", ".supabase-secrets.json"))); URL, KEY = sec["url"], sec["service"]
pem = os.path.join(H, "racines.pem"); CTX = ssl.create_default_context(cafile=pem) if os.path.exists(pem) else ssl.create_default_context()
def call(method, path, body=None, prof=True):
    h = {"apikey": KEY, "Authorization": "Bearer " + KEY, "Content-Type": "application/json"}
    if prof: h.update({"Accept-Profile": "sirh", "Content-Profile": "sirh"})
    r = urllib.request.Request(URL + path, method=method, headers=h, data=None if body is None else json.dumps(body).encode())
    with urllib.request.urlopen(r, timeout=120, context=CTX) as f: t = f.read().decode(); return json.loads(t) if t else None
def main():
    P = call("GET", "/rest/v1/employees?select=id,prenom,nom,dept,site,csp,manager,poste,entree&order=id")
    seed = demo.build(P)
    print("jeu du", seed["date"], {k: len(v) for k, v in seed.items() if isinstance(v, list)})
    print(call("POST", "/rest/v1/rpc/store_seed", {"payload": seed}))
    # remet le mot de passe de démo des comptes affichés sur la page de connexion
    users = call("GET", "/auth/v1/admin/users?per_page=1000", prof=False)["users"]
    ids = set(demo.PERSONAS.values())
    for u in users:
        if (u.get("app_metadata") or {}).get("emp") in ids:
            call("PUT", f"/auth/v1/admin/users/{u['id']}", {"password": "Silvaro-Demo-2026"}, prof=False)
    print("mots de passe de démo réinitialisés")
if __name__ == "__main__": main()
