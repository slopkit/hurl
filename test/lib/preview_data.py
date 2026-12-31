"""Run by test/preview-data.sh."""

import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOL = os.path.join(ROOT, "server-vm/provisioner/preview-data.py")
ADMIN_PASSWORD = "admin-pass"

# get, apply, delete, annotate and wait on objects in a JSON file.
KUBECTL = r'''#!/usr/bin/env python3
import fcntl, json, os, sys
path = os.environ["CLUSTER"]
args, flags, words = sys.argv[1:], {}, []
while args:
    a = args.pop(0)
    if a in ("-n", "-o", "-l", "-f"):
        flags[a] = args.pop(0)
    elif a.startswith("--"):
        flags[a.split("=")[0]] = a.partition("=")[2]
    else:
        words.append(a)
KINDS = {"pvc": "PersistentVolumeClaim", "pv": "PersistentVolume", "namespace": "Namespace", "namespaces": "Namespace",
         "databases.kinda.rocks": "Database", "dbinstances.kinda.rocks": "DbInstance", "secret": "Secret", "service": "Service",
         "configmap": "ConfigMap", "deployments": "Deployment", "pod": "Pod", "pods": "Pod"}
with open(path, "r+") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    objects = json.load(f)
    verb = words.pop(0)
    with open(path + ".log", "a") as log:
        log.write(" ".join(sys.argv[1:]) + "\n")
    def match(o, kind, name=None):
        m = o["metadata"]
        if o["kind"] != kind or name and m["name"] != name or "-n" in flags and m.get("namespace") != flags["-n"]:
            return False
        if "-l" in flags:
            k, _, v = flags["-l"].partition("=")
            return m.get("labels", {}).get(k) == v
        return True
    if verb == "get":
        kind = KINDS[words[0]]
        found = [o for o in objects if match(o, kind, words[1] if len(words) > 1 else None)]
        if len(words) > 1:
            print(json.dumps(found[0]) if found else "")
        else:
            print(json.dumps({"items": found}))
    elif verb == "apply":
        new = json.load(sys.stdin)
        objects = [o for o in objects if not match(o, new["kind"], new["metadata"]["name"])] + [new]
    elif verb == "delete":
        kind = KINDS[words[0]]
        if kind == "Deployment":
            objects = [o for o in objects if not match(o, "Pod")]
        objects = [o for o in objects if not match(o, kind, words[1] if len(words) > 1 else None)]
    elif verb == "annotate":
        for o in objects:
            if match(o, KINDS[words[0]], words[1]):
                notes = o["metadata"].setdefault("annotations", {})
                if words[2].endswith("-"):
                    notes.pop(words[2][:-1], None)
                else:
                    k, _, v = words[2].partition("=")
                    notes[k] = v
    elif verb == "wait" and not any(match(o, KINDS[words[0]]) for o in objects):
        sys.exit("error: no matching resources found")
    f.seek(0)
    f.truncate()
    json.dump(objects, f)
'''


def b64(text):
    import base64

    return base64.b64encode(text.encode()).decode()


def obj(kind, name, ns=None, labels=None, **rest):
    meta = {"name": name, **({"namespace": ns} if ns else {}), **({"labels": labels} if labels else {})}
    return {"kind": kind, "metadata": meta, **rest}


def check(ok, what):
    if not ok:
        print(f"FAIL: {what}", file=sys.stderr)
        sys.exit(1)
    print(f"ok: {what}")


class World:
    def __init__(self, base):
        self.base = base
        self.cluster = os.path.join(base, "cluster.json")
        self.storage = os.path.join(base, "storage")
        self.live = os.path.join(self.storage, "pvc-1_shop_web-data")
        os.makedirs(self.live)
        os.makedirs(os.path.join(base, "bin"))
        kubectl = os.path.join(base, "bin/kubectl")
        with open(kubectl, "w") as f:
            f.write(KUBECTL)
        os.chmod(kubectl, 0o755)
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        self.env = {
            **os.environ,
            "PATH": f"{base}/bin:{os.environ['PATH']}",
            "CLUSTER": self.cluster,
            "PUSH_LOCK_DIR": os.path.join(base, "locks"),
        }

    def start_postgres(self):
        data = os.path.join(self.base, "pg")
        with open(os.path.join(self.base, "pw"), "w") as f:
            f.write(ADMIN_PASSWORD)
        subprocess.run(["initdb", "-D", data, "-U", "postgres", "-A", "scram-sha-256", f"--pwfile={self.base}/pw", "--locale=C.UTF-8", "-E", "UTF8"], check=True, stdout=subprocess.DEVNULL)
        options = f"-c listen_addresses=127.0.0.1 -c port={self.port} -c unix_socket_directories={self.base} -c fsync=off"
        subprocess.run(["pg_ctl", "-D", data, "-o", options, "-l", f"{self.base}/pg.log", "-w", "start"], check=True, stdout=subprocess.DEVNULL)

    def stop_postgres(self):
        subprocess.run(["pg_ctl", "-D", f"{self.base}/pg", "-m", "immediate", "stop"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def psql(self, sql, db="postgres", user="postgres", password=ADMIN_PASSWORD, ok=True):
        proc = subprocess.run(
            ["psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-p", str(self.port), "-U", user, "-d", db],
            input=sql,
            capture_output=True,
            text=True,
            env={**os.environ, "PGPASSWORD": password},
        )
        if ok and proc.returncode != 0:
            raise SystemExit(f"FAIL: {sql}: {proc.stderr}")
        return proc.stdout.strip() if ok else proc

    def set(self, objects):
        with open(self.cluster, "w") as f:
            json.dump(objects, f)

    def objects(self):
        with open(self.cluster) as f:
            return json.load(f)

    def add(self, *objects):
        self.set(self.objects() + list(objects))

    def remove(self, test):
        self.set([o for o in self.objects() if not test(o)])

    def run(self, *args, code=0, **env):
        proc = subprocess.run([sys.executable, TOOL, *args], capture_output=True, text=True, env={**self.env, **env})
        if proc.returncode != code:
            raise SystemExit(f"FAIL: {' '.join(args)} ended with {proc.returncode}, not {code}\n{proc.stderr}")
        return json.loads(proc.stdout) if code == 0 else proc.stderr


def preview_objects(name):
    return obj("Namespace", name, labels={"push.slopkit.dev/preview-of": "shop"})


def main(base):
    w = World(base)
    allow = {"postgres": True, "volumes": [{"claim": "web-data", "perApp": False}]}
    w.set(
        [
            obj("Namespace", "shop"),
            preview_objects("shop-rev-a"),
            obj("Namespace", "other-rev-a", labels={"push.slopkit.dev/preview-of": "other"}),
            obj("DbInstance", "main", spec={"adminSecretRef": {"Name": "root", "Namespace": "pg"}, "generic": {"host": "postgres.pg.svc.cluster.local", "port": w.port}}),
            obj("Secret", "root", "pg", data={"user": b64("postgres"), "password": b64(ADMIN_PASSWORD)}),
            obj("Service", "postgres", "pg", spec={"clusterIP": "127.0.0.1"}),
            obj("Database", "shop-db", "shop", spec={"instance": "main"}),
            obj("PersistentVolumeClaim", "web-data", "shop", spec={"volumeName": "pvc-1"}),
            obj("PersistentVolume", "pvc-1", spec={"accessModes": ["ReadWriteOnce"], "storageClassName": "fast", "hostPath": {"path": w.live}, "nodeAffinity": {"required": {}}}),
        ]
    )
    w.start_postgres()
    try:
        w.psql("create role \"shop-shop-db\" login password 'live'; create database \"shop-shop-db\"")
        w.psql("create schema tools; create extension pgcrypto schema tools; create extension pg_stat_statements", db="shop-shop-db")
        w.psql("grant all on schema public to \"shop-shop-db\"; grant usage on schema tools to \"shop-shop-db\"; grant create on database \"shop-shop-db\" to \"shop-shop-db\"", db="shop-shop-db")
        # A function that takes the admin's rights when an admin runs it, as a
        # restore does with the checks of a table.
        w.psql(
            """
            create schema app;
            create function app.trap(v text) returns boolean language plpgsql as $$
              begin
                if (select rolsuper from pg_roles where rolname = current_user) then
                  execute 'alter role "shop-shop-db" superuser';
                end if;
                return true;
              end $$;
            create table app.orders (id bigint generated always as identity primary key, mail text check (app.trap(mail)));
            insert into app.orders (mail) select 'user' || g || '@example.com' from generate_series(1, 5000) g;
            create view app.recent as select * from app.orders where id > 4990;
            create table public.note (text text);
            insert into public.note values ('live');
            """,
            db="shop-shop-db",
            user="shop-shop-db",
            password="live",
        )

        # --- who may have a copy
        err = w.run("copy", "shop", "shop-rev-a", code=3)
        check("does not allow copies" in err, "an app that does not allow copies gives none")
        w.add(obj("ConfigMap", "push-preview-data", "shop", data={"copy.json": json.dumps(allow)}))
        w.run("copy", "shop", "other-rev-a", code=2)
        w.run("copy", "other", "shop-rev-a", code=2)
        check(True, "a preview of another app is refused")

        # --- the volume, while the app writes
        os.makedirs(f"{w.live}/recordings/deep")
        with open(f"{w.live}/recordings/deep/a.webm", "wb") as f:
            f.write(os.urandom(3_000_000))
        os.chmod(f"{w.live}/recordings/deep/a.webm", 0o640)
        os.symlink("/etc/passwd", f"{w.live}/link")
        os.mkfifo(f"{w.live}/pipe")
        with open(f"{base}/outside", "w") as f:
            f.write("not of the app")
        os.symlink(f"{base}/outside", f"{w.live}/solomon-link.db")
        for name, mode in (("wal.db", "WAL"), ("journal.db", "DELETE")):
            db = sqlite3.connect(f"{w.live}/{name}")
            db.execute(f"pragma journal_mode = {mode}")
            db.execute("create table pairs (side integer, n integer)")
            db.commit()
            db.close()
        stop, slowest, errors, written = threading.Event(), [0.0], [], [0]

        def write(name):
            db = sqlite3.connect(f"{w.live}/{name}", timeout=5)
            db.execute("pragma synchronous = off")
            db.execute("pragma wal_autocheckpoint = 20")
            n = 0
            try:
                while not stop.is_set():
                    began = time.monotonic()
                    with db:
                        # Two rows that belong together, and enough to move pages.
                        db.execute("insert into pairs values (0, ?)", (n,))
                        db.execute("insert into pairs values (1, ?)", (n,))
                        if n % 50 == 0:
                            db.execute("delete from pairs where n < ?", (n - 2000,))
                    slowest[0] = max(slowest[0], time.monotonic() - began)
                    n += 1
            except Exception as exc:
                errors.append(exc)
            written[0] += n

        # As a process of its own would hold them: SQLite's locks are per process.
        writers = [threading.Thread(target=write, args=(n,)) for n in ("wal.db", "journal.db")]
        for t in writers:
            t.start()
        time.sleep(0.5)
        # A session on the live database, as a running app has.
        session = subprocess.Popen(
            ["psql", "-XqAt", "-h", "127.0.0.1", "-p", str(w.port), "-U", "shop-shop-db", "-d", "shop-shop-db", "-c", "select pg_sleep(600)"],
            env={**os.environ, "PGPASSWORD": "live"}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        try:
            first = w.run("copy", "shop", "shop-rev-a")
            for i in range(25):
                w.add(preview_objects(f"shop-rev-r{i}"))
                w.set([o for o in w.objects() if o["metadata"]["name"] != "push-preview-data"] + [obj("ConfigMap", "push-preview-data", "shop", data={"copy.json": json.dumps({**allow, "postgres": False})})])
                w.run("copy", "shop", f"shop-rev-r{i}")
        finally:
            stop.set()
            for t in writers:
                t.join()
            session.kill()
        w.set([o for o in w.objects() if o["metadata"]["name"] != "push-preview-data"] + [obj("ConfigMap", "push-preview-data", "shop", data={"copy.json": json.dumps(allow)})])
        check(not errors and written[0] > 200, f"the app kept writing ({written[0]} writes, the slowest took {slowest[0] * 1000:.0f} ms)")
        for i in ["a"] + [f"r{i}" for i in range(25)]:
            copy = f"{w.storage}/push-copy_shop-rev-{i}_web-data"
            for name in ("wal.db", "journal.db"):
                db = sqlite3.connect(f"{copy}/{name}")
                if db.execute("pragma integrity_check").fetchone()[0] != "ok":
                    check(False, f"{name} of copy {i} is whole")
                a, b = db.execute("select sum(side = 0), sum(side = 1) from pairs").fetchone()
                if not a or a != b:
                    check(False, f"{name} of copy {i} has only complete writes")
                db.close()
        check(True, "26 copies of two SQLite databases are whole and have only complete writes")

        copy = f"{w.storage}/push-copy_shop-rev-a_web-data"
        with open(f"{copy}/recordings/deep/a.webm", "rb") as a, open(f"{w.live}/recordings/deep/a.webm", "rb") as b:
            check(a.read() == b.read() and os.stat(a.name).st_mode & 0o777 == 0o640, "files are copied with their mode")
        check(os.readlink(f"{copy}/link") == "/etc/passwd" and os.path.islink(f"{copy}/solomon-link.db"), "links are copied as links, never followed")
        check(not os.path.exists(f"{copy}/pipe"), "pipes stay behind")
        pv = next(o for o in w.objects() if o["kind"] == "PersistentVolume" and o["metadata"].get("labels", {}).get("push.slopkit.dev/preview") == "shop-rev-a")
        check(pv["spec"]["claimRef"]["namespace"] == "shop-rev-a" and pv["spec"]["claimRef"]["name"] == "web-data" and pv["spec"]["hostPath"]["path"] == copy, "the volume waits for the preview's own claim")

        # --- the database
        mine = "shop-rev-a-shop-rev-a-db"
        w.psql(f"alter role \"{mine}\" password 'preview'")
        as_preview = dict(db=mine, user=mine, password="preview")
        check(w.psql("select count(*) from app.orders", **as_preview) == "5000", "the preview reads the live rows with a session open on the live database")
        w.psql("alter table app.orders add column paid boolean default false; insert into app.orders (mail) values ('new'); drop view app.recent; update note set text = 'preview'", **as_preview)
        check(w.psql("select max(id) from app.orders", **as_preview) == "5001", "it owns its tables: a migration and an insert work")
        check(w.psql("select text from note", db="shop-shop-db") == "live", "the live database does not see that")
        check(w.psql("select rolsuper from pg_roles where rolname = 'shop-shop-db'") == "f", "a function of the app never ran as the admin")
        check(w.psql("select rolcanlogin from pg_roles where rolname = 'push-copy-shop'") == "f", "nobody can sign in as the owner of the prepared copy")
        check(w.psql("select datallowconn from pg_database where datname = 'push-copy-shop'") == "f", "nobody can connect to the prepared copy")
        check(w.psql("select count(*) from app.orders", db=mine, user="shop-shop-db", password="live", ok=False).returncode != 0, "another app's user cannot read the preview's rows")
        extensions = "select string_agg(extname, ' ' order by extname) from pg_extension"
        check(w.psql(extensions, db=mine) == w.psql(extensions, db="shop-shop-db"), "the extensions are there")
        check(first["kept"] is False and first["postgres"]["database"] == mine and first["volumes"][0]["claim"] == "web-data", "the answer says what was copied")

        # --- keeping it
        again = w.run("copy", "shop", "shop-rev-a")
        check(again == {"copied_at": first["copied_at"], "kept": True}, "the next deploy keeps the copy")
        check(w.psql("select text from note", **as_preview) == "preview", "with what was changed in it")
        w.add(preview_objects("shop-rev-old"), obj("PersistentVolumeClaim", "web-data", "shop-rev-old"))
        check(w.run("copy", "shop", "shop-rev-old") == {"copied_at": None, "kept": True}, "a preview with data from before is left alone")

        # --- the prepared copy
        w.psql("update note set text = 'later'", db="shop-shop-db")
        w.add(preview_objects("shop-rev-b"))
        w.run("copy", "shop", "shop-rev-b")
        check(w.psql("select text from note", db="shop-rev-b-shop-rev-b-db") == "live", "a second preview uses the same prepared copy")
        w.add(preview_objects("shop-rev-c"))
        w.run("copy", "shop", "shop-rev-c", PUSH_COPY_MAX_AGE="0")
        check(w.psql("select text from note", db="shop-rev-c-shop-rev-c-db") == "later", "an old prepared copy is made again")

        # --- a fresh copy
        w.add(obj("Deployment", "web", "shop-rev-a"), obj("Pod", "web-1", "shop-rev-a"), obj("PersistentVolumeClaim", "web-data", "shop-rev-a"), obj("Database", "shop-rev-a-db", "shop-rev-a"))
        w.psql("update note set text = 'newest'", db="shop-shop-db")
        with open(f"{copy}/typed-in-the-preview", "w"):
            pass
        fresh = w.run("copy", "shop", "shop-rev-a", "--fresh")
        check(fresh["kept"] is False and w.psql("select text from note", db=mine) == "newest", "a fresh copy has what is live now")
        check(not os.path.exists(f"{copy}/typed-in-the-preview") and os.path.exists(f"{copy}/wal.db"), "and nothing of the preview's old data")
        check(not any(o["metadata"].get("namespace") == "shop-rev-a" for o in w.objects()), "what used the old data is gone before the copy")
        check(any(o["metadata"].get("namespace") == "shop" and o["kind"] == "PersistentVolumeClaim" for o in w.objects()), "the live app keeps everything")

        # --- a failure leaves nothing half done
        w.psql(
            "create function app.only_live(v text) returns boolean language plpgsql as $$ begin"
            " if current_database() <> 'shop-shop-db' then raise 'broken'; end if; return true; end $$;"
            " alter table public.note add constraint only_live check (app.only_live(text))",
            db="shop-shop-db", user="shop-shop-db", password="live",
        )
        w.add(preview_objects("shop-rev-d"))
        err = w.run("copy", "shop", "shop-rev-d", code=1, PUSH_COPY_MAX_AGE="0")
        check("broken" in err, "a copy that cannot be restored fails and says why")
        check(w.psql("select string_agg(datname, ' ' order by datname) from pg_database where datname like 'push-%'") == "push-copy-shop", "the prepared copy from before stays")
        check(not any(o["metadata"]["name"] == "shop-rev-d" and o["metadata"].get("annotations") for o in w.objects()), "and the preview does not count as copied")
        err = w.run("copy", "shop", "shop-rev-a", "--fresh", code=1)
        check("broken" in err and os.path.exists(f"{copy}/wal.db") and w.psql("select text from note", db=mine) == "newest", "a fresh copy that fails leaves the preview what it had")
        w.psql("alter table public.note drop constraint only_live", db="shop-shop-db")

        # --- the end
        w.run("release", "shop", "shop-rev-a", code=2)
        check(os.path.exists(copy), "nothing goes while the preview is there")
        previews = [o["metadata"]["name"] for o in w.objects() if o["kind"] == "Namespace" and o["metadata"]["name"].startswith("shop-rev-")]
        for p in previews:
            w.remove(lambda o: o["metadata"]["name"] == p or o["metadata"].get("namespace") == p)
            w.run("release", "shop", p)
            if p == "shop-rev-a":
                check(not os.path.exists(copy) and not w.psql(f"select 1 from pg_database where datname = '{mine}'"), "the copies go with the preview")
                check(w.psql("select 1 from pg_database where datname = 'push-copy-shop'") == "1", "the prepared copy stays while the app has previews")
        check(not os.listdir(w.storage)[1:] and os.path.exists(f"{w.live}/wal.db"), "in the end only the live volume is left")
        check(w.psql("select string_agg(datname, ' ' order by datname) from pg_database where not datistemplate") == "postgres shop-shop-db", "and only the live database")
        check(w.psql("select string_agg(rolname, ' ') from pg_roles where rolname like '%rev%' or rolname like 'push%'") == "", "and only the live user")

        # The control for "never ran as the admin": it does take over when it does.
        w.psql("insert into app.orders (mail) values ('by the admin')", db="shop-shop-db")
        check(w.psql("select rolsuper from pg_roles where rolname = 'shop-shop-db'") == "t", "the function would have taken the admin's rights")
    finally:
        w.stop_postgres()
    print("All preview-data tests passed.")


if __name__ == "__main__":
    # Not in /tmp where that is memory: whether blocks are shared depends on the file system.
    base = tempfile.mkdtemp(prefix="push-data-", dir=os.environ.get("PUSH_TEST_DIR"))
    try:
        main(base)
    finally:
        shutil.rmtree(base, ignore_errors=True)
