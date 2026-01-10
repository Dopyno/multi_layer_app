# README — Deploy automat Multi-layer App (Backend Node.js + Frontend Next.js + MariaDB) fără PM2

Acest repository conține scriptul `deploy.sh`, care automatizează instalarea/actualizarea și pornirea unei aplicații multi-layer:

* **Backend**: Node.js (rulează pe portul `5000`)
* **Frontend**: Next.js (rulează pe portul `3000`)
* **Bază de date**: MariaDB (DB `mydb` + user dedicat)

Scriptul este idempotent (poate fi rulat de mai multe ori) și încearcă să curețe procesele vechi înainte de a porni aplicațiile.

---

## Cerințe

Scriptul este gândit pentru un server Linux (ex. Ubuntu/Debian) cu:

* `git`
* `node`, `npm`
* `curl`
* `mysql` (client MariaDB)
* `mariadb-server`
* `lsof` (folosit pentru eliberarea porturilor)

Dacă lipsesc pachete, scriptul încearcă să le instaleze automat (prin `apt-get`).

---

## Configurare

În partea de sus a scriptului există variabilele principale:

* `APP_USER="devop"` — utilizatorul sub care rulează aplicațiile (backend + frontend)
* `REPO_URL="git@github.com:Dopyno/multi_layer_app.git"` — repository-ul aplicației
* `REPO_DIR="/opt/multi_layer_app/multi_layer_application/multi_layer_app"` — path-ul unde se clonează/actualizează codul
* `DB_NAME="mydb"`, `DB_USER="myapp_user"`, `DB_PASS="myapp_password"` — credențiale DB create automat în MariaDB
* `LOG_FILE="/var/log/multiapp_deploy.log"` — log general de deploy
* PID files:

  * `BACKEND_PID="/tmp/multiapp/backend.pid"`
  * `FRONTEND_PID="/tmp/multiapp/frontend.pid"`

---

## Cum rulezi scriptul

1. Fă scriptul executabil:

```bash
chmod +x deploy.sh
```

2. Rulează ca root:

```bash
sudo ./deploy.sh
```

Scriptul va afișa progresul în consolă și va scrie log complet în:

```bash
/var/log/multiapp_deploy.log
```

---

## Ce face scriptul (pe pași)

### 1) Verifică drepturi de root

Funcția `require_root()` oprește scriptul dacă nu este rulat cu `sudo/root`.

### 2) Configurează logurile și directorul PID

`setup_logging()`:

* creează `/var/log/multiapp_deploy.log`
* creează `/tmp/multiapp` (deținut de `devop`, permisiuni `750`)
* pregătește fișierele PID

### 3) Verifică și instalează prerechizite

`check_prerequisites()` verifică dacă există `git`, `node`, `npm`, `curl`, `mysql`.
Dacă lipsesc, încearcă să instaleze prin `apt-get`.

### 4) Pornește MariaDB și creează DB + user

* `ensure_mariadb_running()` pornește și enable-uiește serviciul `mariadb`
* `setup_database()` creează:

  * DB `mydb`
  * user `myapp_user` cu parola setată
  * tabelul `data` (dacă nu există)

### 5) Sincronizează codul din Git

`git_sync()`:

* rulează ca `devop` (pentru a folosi cheile SSH ale userului)
* dacă repo există: face `stash`, `fetch`, `pull` (sau `reset --hard` dacă e nevoie)
* dacă nu există: face `git clone`

### 6) Build backend + frontend

* `build_backend()`: `npm install --production` în `backend`
* `build_frontend()`: `npm install` + `npm run build` în `frontend`

### 7) Oprește serviciile existente

`stop_services()`:

* oprește backend/frontend pe baza PID file-urilor (`backend.pid`, `frontend.pid`)
* are fallback: omoară orice proces care ascultă pe porturile `5000` și `3000`
* folosește și `lsof` (`kill_listeners_on_port`) pentru a elimina „procese orphan” (ex. `next-server` rămas pornit)

Scopul este să prevină eroarea:
`EADDRINUSE: address already in use`

### 8) Pornește backend + frontend

`start_services()`:

* golește logurile aplicațiilor:

  * `backend/app.log`
  * `frontend/app.log`
* pornește backend ca `devop` cu env-urile DB:

  * `DB_HOST`, `DB_NAME`, `DB_USER`, `DB_PASS`, `DB_PASSWORD`
  * `PORT=5000`
  * rulează `nohup node index.js ... &` și scrie PID în `backend.pid`
* pornește frontend ca `devop`:

  * `PORT=3000`
  * rulează `nohup npm run start ... &` și scrie PID în `frontend.pid`

După start, scriptul verifică imediat dacă procesele au rămas active (nu au murit instant).

### 9) Health checks

`health_check()`:

* backend: verifică `http://localhost:5000/api/data`
* frontend: verifică `http://localhost:3000`
* verifică și că PID-ul frontend este în viață; dacă portul 3000 răspunde dar PID-ul tău e mort, scriptul oprește deploy-ul (caz „port servit de alt proces”).

### 10) Cleanup

`cleanup()` șterge loguri mai vechi de 7 zile din proiect (doar fișiere `.log`).

---

## Unde găsești logurile

* Log deploy:

```bash
tail -f /var/log/multiapp_deploy.log
```

* Log backend:

```bash
tail -f /opt/multi_layer_app/multi_layer_application/multi_layer_app/backend/app.log
```

* Log frontend:

```bash
tail -f /opt/multi_layer_app/multi_layer_application/multi_layer_app/frontend/app.log
```

---

## Comenzi utile

### Verificare procese (PID-uri)

```bash
cat /tmp/multiapp/backend.pid
cat /tmp/multiapp/frontend.pid
ps -fp $(cat /tmp/multiapp/backend.pid)
ps -fp $(cat /tmp/multiapp/frontend.pid)
```

### Verificare porturi

```bash
sudo ss -ltnp | egrep ':3000|:5000'
```

### Oprire manuală

```bash
sudo kill $(cat /tmp/multiapp/backend.pid)
sudo kill $(cat /tmp/multiapp/frontend.pid)
```

### Test API backend

```bash
curl -i http://localhost:5000/api/data
```

---

## Probleme frecvente și soluții

### 1) `EADDRINUSE :::3000` (port ocupat)

Cauză: există un Next server vechi care încă ascultă pe 3000.
Soluție: scriptul deja încearcă să omoare procesele cu `lsof/ss`. Dacă persistă, verifică:

```bash
sudo ss -ltnp | grep ':3000'
sudo lsof -iTCP:3000 -sTCP:LISTEN -n -P
```
