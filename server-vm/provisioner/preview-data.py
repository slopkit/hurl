#!/usr/bin/env python3
"""Gives a preview a copy of its app's live data: Postgres and volumes.

Runs as root on the cluster host with the admin kubeconfig, for provision-app.sh
and provision-server.py. A deploy job never gets a login to live data.

  preview-data.py copy <app> <preview> [--fresh]   prints what the preview has, as JSON
  preview-data.py release <app> <preview>          after the preview's namespace is gone

An app allows it with `app.previewData = "copy"` in the deploy.nix of its default
branch. The production deploy then leaves the ConfigMap `push-preview-data` in the
app's namespace, and only that counts: what a branch says about itself does not.

Postgres refuses to copy a database that somebody is connected to. So there is one
prepared copy per app, `push-copy-<app>`, made with pg_dump while the app runs, and
previews get clones of that. On Postgres 18 and btrfs or XFS a clone shares its disk
blocks with the prepared copy, which takes seconds and almost no space. Volumes are
cloned from the live files directly, in the same way.

Exit codes as in provision-app.sh: 0 ok, 2 invalid request, 3 the app does not allow
copies, 1 failure.
"""

import base64
import contextlib
import datetime
import errno
import fcntl
import hashlib
import json
import os
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import time

ALLOWED = "push-preview-data"
COPIED_AT = "push.slopkit.dev/data-copied-at"
PREVIEW_OF = "push.slopkit.dev/preview-of"
PREVIEW = "push.slopkit.dev/preview"
# The comment on databases that are ours to drop.
MARK = "push preview data"
DIR_PREFIX = "push-copy_"

LOCKS = os.environ.get("PUSH_LOCK_DIR", "/run/push-provisioner")
MAX_AGE = int(os.environ.get("PUSH_COPY_MAX_AGE", 24 * 3600))
KUBECONFIG = os.environ.get("PUSH_ADMIN_KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

FICLONE = 0x40049409
NO_CLONE = (errno.EOPNOTSUPP, errno.ENOTTY, errno.EXDEV, errno.EINVAL, errno.ENOSYS)


class Failed(Exception):
    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


def say(message):
    print(message, file=sys.stderr, flush=True)


# --- Kubernetes -------------------------------------------------------------


def kubectl(*args, stdin=None):
    proc = subprocess.run(
        ["kubectl", *args],
        input=stdin,
        capture_output=True,
        text=True,
        env={**os.environ, "KUBECONFIG": KUBECONFIG},
    )
    if proc.returncode != 0:
        raise Failed(f"kubectl {' '.join(args[:3])}: {proc.stderr.strip()}")
    return proc.stdout


def get(*args):
    """One object or a list, None when it does not exist."""
    out = kubectl("get", *args, "--ignore-not-found", "-o", "json")
    return json.loads(out) if out.strip() else None


def items(*args):
    return (get(*args) or {}).get("items", [])


# --- Files ------------------------------------------------------------------


def copy_bytes(src, dst):
    """Copies an open file into an open, empty one. Says whether the two share blocks."""
    try:
        fcntl.ioctl(dst, FICLONE, src)
        return True
    except OSError as exc:
        if exc.errno not in NO_CLONE:
            raise
    os.lseek(src, 0, os.SEEK_SET)
    while chunk := os.read(src, 4 * 1024 * 1024):
        view = memoryview(chunk)
        while view:
            view = view[os.write(dst, view) :]
    return False


# SQLite's own lock bytes (its "File Locking" and "WAL-mode File Format" pages).
# Whoever holds them keeps every writer and every checkpoint out, so the files do
# not change while they are copied. Using them instead of the SQLite library means
# that root never parses a file that an app wrote.
SQLITE_MAGIC = b"SQLite format 3\0"
SQLITE_RESERVED = 0x40000001
WAL_WRITE, WAL_CHECKPOINT = 120, 121


def lock_byte(fd, at, until):
    """Waits in the kernel, which wakes it as soon as the byte is free. Asking
    again and again loses against an app that writes all the time."""

    def late(*_):
        raise Failed("a SQLite database stayed locked for 30 seconds")

    before = signal.signal(signal.SIGALRM, late)
    signal.setitimer(signal.ITIMER_REAL, max(until - time.monotonic(), 0.01))
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX, 1, at)
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, before)


class Tree:
    """Copies a volume while the app writes to it.

    An app controls the names in its volume and could swap a directory for a link
    to the host's files. So nothing here follows a link: each name is opened
    relative to its open directory, with O_NOFOLLOW.
    """

    def __init__(self):
        self.files = 0
        self.bytes = 0
        self.shared = True

    def opened(self, name, at, flags=os.O_RDONLY):
        return os.open(name, flags | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK, dir_fd=at)

    def file(self, src, dst_dir, name, info):
        dst = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600, dir_fd=dst_dir)
        try:
            self.shared = copy_bytes(src, dst) and self.shared
            self.like(dst, info)
        finally:
            os.close(dst)
        self.files += 1
        self.bytes += info.st_size

    def like(self, fd, info):
        os.fchown(fd, info.st_uid, info.st_gid)
        os.fchmod(fd, stat.S_IMODE(info.st_mode))
        os.utime(fd, ns=(info.st_atime_ns, info.st_mtime_ns))

    def sqlite(self, src, src_dir, dst_dir, name):
        """A database and its log, as they are between two writes."""
        until = time.monotonic() + 30
        os.lseek(src, 18, os.SEEK_SET)
        wal_mode = 2 in os.read(src, 2)
        held = []
        try:
            if wal_mode:
                # Without this file nobody has the database open.
                with contextlib.suppress(FileNotFoundError):
                    held.append(self.opened(name + "-shm", src_dir, os.O_RDWR))
                    lock_byte(held[0], WAL_WRITE, until)
                    lock_byte(held[0], WAL_CHECKPOINT, until)
            else:
                lock_byte(src, SQLITE_RESERVED, until)
            self.file(src, dst_dir, name, os.fstat(src))
            if wal_mode:
                with contextlib.suppress(FileNotFoundError):
                    log = self.opened(name + "-wal", src_dir)
                    held.append(log)
                    self.file(log, dst_dir, name + "-wal", os.fstat(log))
        finally:
            for fd in held:
                os.close(fd)

    def directory(self, src_dir, dst_dir):
        names = os.listdir(src_dir)
        databases = set()
        for name in names:
            try:
                info = os.stat(name, dir_fd=src_dir, follow_symlinks=False)
                if not stat.S_ISREG(info.st_mode):
                    continue
                # Writable, because a lock needs that.
                fd = self.opened(name, src_dir, os.O_RDWR)
            except OSError as exc:
                if exc.errno in (errno.ENOENT, errno.ELOOP, errno.ETXTBSY):
                    continue
                raise
            try:
                if os.read(fd, 16) == SQLITE_MAGIC:
                    databases.add(name)
                    self.sqlite(fd, src_dir, dst_dir, name)
            finally:
                os.close(fd)
        # Copied with the database, or made again when it is opened.
        done = {db + end for db in databases for end in ("", "-wal", "-shm", "-journal")}
        for name in names:
            if name in done:
                continue
            try:
                self.entry(name, src_dir, dst_dir)
            except OSError as exc:
                # The app removed or replaced it meanwhile.
                if exc.errno not in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR):
                    raise

    def entry(self, name, src_dir, dst_dir):
        info = os.stat(name, dir_fd=src_dir, follow_symlinks=False)
        if stat.S_ISLNK(info.st_mode):
            os.symlink(os.readlink(name, dir_fd=src_dir), name, dir_fd=dst_dir)
            os.chown(name, info.st_uid, info.st_gid, dir_fd=dst_dir, follow_symlinks=False)
        elif stat.S_ISDIR(info.st_mode):
            src = self.opened(name, src_dir, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.mkdir(name, 0o700, dir_fd=dst_dir)
                dst = self.opened(name, dst_dir, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    self.directory(src, dst)
                    self.like(dst, os.fstat(src))
                finally:
                    os.close(dst)
            finally:
                os.close(src)
        elif stat.S_ISREG(info.st_mode):
            src = self.opened(name, src_dir)
            try:
                self.file(src, dst_dir, name, os.fstat(src))
            finally:
                os.close(src)
        # Sockets, pipes and devices belong to a process, not to the data.


def can_clone(directory):
    """Whether files in this directory can share their blocks."""
    probe = os.path.join(directory, f".push-probe-{secrets.token_hex(4)}")
    try:
        with open(probe, "wb") as a, open(probe + "2", "wb") as b:
            a.write(b"x" * 4096)
            a.flush()
            with open(probe, "rb") as r:
                fcntl.ioctl(b.fileno(), FICLONE, r.fileno())
        return True
    except OSError:
        return False
    finally:
        for path in (probe, probe + "2"):
            with contextlib.suppress(FileNotFoundError):
                os.unlink(path)


def copy_tree(source, target):
    """Copies a directory to a new one, which appears only when it is complete."""
    parent = os.path.dirname(target)
    if not can_clone(parent):
        needed = int(subprocess.run(["du", "-sxB1", source], capture_output=True, text=True).stdout.split()[0])
        free = shutil.disk_usage(parent).free
        if needed > free * 0.8:
            raise Failed(f"a copy of {source} needs {needed >> 20} MB, and {parent} has {free >> 20} MB free")
    part = target + ".part"
    shutil.rmtree(part, ignore_errors=True)
    shutil.rmtree(target, ignore_errors=True)
    os.mkdir(part, 0o700)
    tree = Tree()
    src = os.open(source, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    dst = os.open(part, os.O_RDONLY | os.O_DIRECTORY)
    try:
        tree.directory(src, dst)
        tree.like(dst, os.fstat(src))
    finally:
        os.close(src)
        os.close(dst)
    os.rename(part, target)
    return tree


# --- Volumes ----------------------------------------------------------------


def volume_path(volume):
    spec = volume["spec"]
    path = (spec.get("hostPath") or spec.get("local") or {}).get("path")
    if not path or not os.path.isabs(path) or not os.path.isdir(path):
        raise Failed(f"volume {volume['metadata']['name']} is no directory on this host, so Push cannot copy it")
    return path


def copy_volume(app, preview, claim, preview_claim):
    pvc = get("pvc", claim, "-n", app)
    name = ((pvc or {}).get("spec") or {}).get("volumeName")
    if not name:
        say(f"{app} has no volume {claim} yet; the preview starts with an empty one")
        return None
    volume = get("pv", name)
    source = volume_path(volume)
    target = os.path.join(os.path.dirname(source), f"{DIR_PREFIX}{preview}_{preview_claim}")
    began = time.monotonic()
    tree = copy_tree(source, target)
    took = time.monotonic() - began
    say(f"copied {tree.files} files, {tree.bytes >> 20} MB, of {claim} in {took:.1f} s, {'sharing blocks' if tree.shared else 'in full'}")
    spec = {
        # The branch may ask for more than the live volume has. The size of a
        # directory on the host is only a name, and a volume that is too small
        # would be passed over for a new, empty one.
        "capacity": {"storage": "100Ti"},
        "accessModes": volume["spec"]["accessModes"],
        "storageClassName": volume["spec"].get("storageClassName", ""),
        # `release` deletes the directory. The storage provisioner did not make it.
        "persistentVolumeReclaimPolicy": "Retain",
        "claimRef": {"apiVersion": "v1", "kind": "PersistentVolumeClaim", "namespace": preview, "name": preview_claim},
        "hostPath": {"path": target, "type": "Directory"},
    }
    if "nodeAffinity" in volume["spec"]:
        spec["nodeAffinity"] = volume["spec"]["nodeAffinity"]
    kubectl(
        "apply",
        "-f",
        "-",
        stdin=json.dumps(
            {
                "apiVersion": "v1",
                "kind": "PersistentVolume",
                "metadata": {
                    "name": "push-copy-" + hashlib.sha256(f"{preview}/{preview_claim}".encode()).hexdigest()[:20],
                    "labels": {PREVIEW_OF: app, PREVIEW: preview},
                },
                "spec": spec,
            }
        ),
    )
    return {"claim": claim, "files": tree.files, "bytes": tree.bytes, "shared": tree.shared}


def drop_volumes(preview):
    for volume in items("pv", "-l", f"{PREVIEW}={preview}"):
        path = (volume["spec"].get("hostPath") or {}).get("path", "")
        kubectl("delete", "pv", volume["metadata"]["name"], "--ignore-not-found", "--timeout=60s")
        if os.path.basename(path).startswith(f"{DIR_PREFIX}{preview}_"):
            shutil.rmtree(path, ignore_errors=True)
            shutil.rmtree(path + ".part", ignore_errors=True)


# --- Postgres ---------------------------------------------------------------


def ident(name):
    return '"' + name.replace('"', '""') + '"'


def literal(text):
    return "'" + text.replace("'", "''") + "'"


def pg_name(name):
    """The name as Postgres keeps it: it cuts longer ones to 63 bytes."""
    return name[:63]


def prepared_name(app):
    return "push-copy-" + (app if len(app) <= 49 else hashlib.sha256(app.encode()).hexdigest()[:20])


class Postgres:
    def __init__(self, instance):
        found = get("dbinstances.kinda.rocks", instance)
        if not found:
            raise Failed(f"DbInstance {instance} does not exist")
        spec = found["spec"]
        ref = {k.lower(): v for k, v in spec["adminSecretRef"].items()}
        secret = get("secret", ref["name"], "-n", ref["namespace"])
        if not secret:
            raise Failed(f"DbInstance {instance} names a Secret that does not exist")
        value = lambda key: base64.b64decode(secret["data"][key]).decode()
        self.env = {
            **os.environ,
            "PGHOST": self.address(spec["generic"]["host"]),
            "PGPORT": str(spec["generic"].get("port", 5432)),
            "PGUSER": value("user"),
            "PGPASSWORD": value("password"),
            "PGCONNECT_TIMEOUT": "10",
            "PGOPTIONS": "-c client_min_messages=error",
        }
        self.admin = self.env["PGUSER"]

    def address(self, host):
        """The host does not use the cluster's DNS."""
        parts = host.split(".")
        if len(parts) >= 3 and parts[2] == "svc":
            service = get("service", parts[0], "-n", parts[1])
            ip = ((service or {}).get("spec") or {}).get("clusterIP")
            if ip and ip != "None":
                return ip
        return host

    def psql(self, *commands, db="postgres", env=None):
        args = ["psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-d", db]
        # Through stdin: arguments are visible to every process of the host.
        proc = subprocess.run(args, input=";\n".join(commands) + ";\n", capture_output=True, text=True, env=env or self.env)
        if proc.returncode != 0:
            raise Failed(f"Postgres: {proc.stderr.strip()}")
        return proc.stdout.strip()

    def comment(self, db):
        """None without the database, '' without a comment."""
        rows = self.psql(
            f"select coalesce(shobj_description(oid, 'pg_database'), '') || '|' from pg_database where datname = {literal(db)}"
        )
        return rows.rsplit("|", 1)[0] if rows else None

    def has_role(self, role):
        return self.psql(f"select 1 from pg_roles where rolname = {literal(role)}") == "1"

    def prepare(self, app, live, fresh):
        """The prepared copy of the live database. Returns its name and when it was made."""
        base = prepared_name(app)
        note = self.comment(base) or ""
        if note.startswith(MARK) and not fresh:
            at = datetime.datetime.fromisoformat(note[len(MARK) + 1 :])
            if (now() - at).total_seconds() < MAX_AGE:
                say(f"the prepared copy of {live} is from {note[len(MARK) + 1 :]}")
                return base, at

        row = self.psql(
            "select json_build_object('encoding', pg_encoding_to_char(encoding), 'collate', datcollate, 'ctype', datctype,"
            " 'provider', datlocprovider, 'locale', datlocale)"
            f" from pg_database where datname = {literal(live)}"
        )
        if not row:
            raise Failed(f"the live database {live} does not exist")
        kind = json.loads(row)
        at, began = now(), time.monotonic()
        new = base[:59] + "-new"
        # The schema's functions run while it is restored. They must not do so as
        # the admin, so this role owns the copy and restores it, with a password
        # that lasts as long as that takes.
        password = secrets.token_hex(24)
        if not self.has_role(base):
            self.psql(f"create role {ident(base)}")
        create = (
            f"create database {ident(new)} template template0 encoding {literal(kind['encoding'])}"
            f" lc_collate {literal(kind['collate'])} lc_ctype {literal(kind['ctype'])}"
        )
        if kind["provider"] == "i":
            create += f" locale_provider icu icu_locale {literal(kind['locale'])}"
        elif kind["provider"] == "b":
            create += f" locale_provider builtin builtin_locale {literal(kind['locale'])}"
        self.psql(f"drop database if exists {ident(new)} with (force)", create)
        try:
            self.psql(
                f"alter database {ident(new)} owner to {ident(base)}",
                f"alter role {ident(base)} login nosuperuser nocreatedb nocreaterole password {literal(password)}",
            )
            extensions = json.loads(
                self.psql(
                    "select coalesce(json_agg(json_build_array(extname, nspname) order by e.oid), '[]') from pg_extension e"
                    " join pg_namespace n on n.oid = extnamespace where extname <> 'plpgsql'",
                    db=live,
                )
            )
            # Making an extension takes the admin's rights.
            schemas = sorted({schema for _, schema in extensions if schema != "public" and not schema.startswith("pg_")})
            for schema in schemas:
                self.psql(f"create schema {ident(schema)} authorization {ident(base)}", db=new)
            for name, schema in extensions:
                self.psql(f"create extension if not exists {ident(name)} schema {ident(schema)} cascade", db=new)
            self.restore(live, new, {**self.env, "PGUSER": base, "PGPASSWORD": password}, schemas)
            self.psql(
                f"alter role {ident(base)} nologin password null",
                f"alter database {ident(new)} owner to {ident(self.admin)}",
                f"drop database if exists {ident(base)} with (force)",
                f"alter database {ident(new)} rename to {ident(base)}",
                # Nobody can connect, so a clone never finds it in use, and the
                # nightly dump of all databases leaves it out.
                f"alter database {ident(base)} allow_connections false",
                f"comment on database {ident(base)} is {literal(f'{MARK} {at.isoformat()}')}",
            )
        except BaseException:
            self.psql(f"alter role {ident(base)} nologin password null", f"drop database if exists {ident(new)} with (force)")
            raise
        say(f"prepared a new copy of {live} in {time.monotonic() - began:.1f} s")
        return base, at

    def restore(self, live, new, as_owner, schemas):
        dump = subprocess.Popen(
            ["pg_dump", "--no-owner", "--no-privileges", "--no-comments", "--no-publications", "--no-subscriptions", "--no-security-labels", live],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=self.env,
        )
        source = dump.stdout
        if schemas:
            # They are there already, with their extensions.
            lines = {f"CREATE SCHEMA {name};" for schema in schemas for name in (schema, ident(schema))}
            source = subprocess.Popen(
                ["grep", "-vxF", *(part for line in sorted(lines) for part in ("-e", line))], stdin=dump.stdout, stdout=subprocess.PIPE
            ).stdout
            dump.stdout.close()
        load = subprocess.Popen(
            ["psql", "-Xq", "-v", "ON_ERROR_STOP=1", "-d", new],
            stdin=source,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            env={**as_owner, "PGOPTIONS": "-c client_min_messages=error -c synchronous_commit=off -c maintenance_work_mem=256MB"},
        )
        source.close()
        _, load_err = load.communicate()
        dump_err = dump.stderr.read()
        # A dump that is cut off loads without an error, so both have to say yes.
        if dump.wait() != 0 and load.returncode == 0:
            raise Failed(f"pg_dump of {live}: {dump_err.decode().strip()}")
        if load.returncode != 0:
            raise Failed(f"restoring the copy of {live}: {load_err.decode().strip()}")
        self.psql("analyze", db=new, env=as_owner)

    def clone(self, base, target, at):
        """A database and its user as db-operator would make them. It then finds both and only sets the password."""
        began = time.monotonic()
        existing = self.comment(target)
        if existing is not None and not existing.startswith(MARK):
            raise Failed(f"database {target} exists and is not a copy that Push made")
        self.psql(f"drop database if exists {ident(target)} with (force)")
        # What the option means depends on the server's file system, and that is
        # only known when it is tried.
        shared = int(self.psql("show server_version_num")) >= 180000
        if shared:
            try:
                self.psql("set file_copy_method = clone", f"create database {ident(target)} template {ident(base)} strategy file_copy")
            except Failed as exc:
                say(f"no clone here, so a full copy: {exc}")
                shared = False
        if not shared:
            self.psql(f"create database {ident(target)} template {ident(base)}")
        self.psql(f"comment on database {ident(target)} is {literal(f'{MARK} {at.isoformat()}')}")
        if not self.has_role(target):
            self.psql(f"create role {ident(target)} login password {literal(secrets.token_hex(24))}")
        self.psql(f"reassign owned by {ident(base)} to {ident(target)}", db=target)
        say(f"cloned the prepared copy into {target} in {time.monotonic() - began:.1f} s, {'sharing blocks' if shared else 'in full'}")
        size = int(self.psql(f"select pg_database_size({literal(target)})"))
        return {"database": target, "bytes": size, "shared": shared}

    def drop_copy(self, target):
        if (self.comment(target) or "").startswith(MARK):
            self.psql(f"drop database if exists {ident(target)} with (force)")
            if self.has_role(target):
                self.psql(f"drop role {ident(target)}")

    def drop_prepared(self, app):
        base = prepared_name(app)
        if (self.comment(base) or "").startswith(MARK):
            self.psql(f"drop database {ident(base)} with (force)")
        if self.has_role(base):
            self.psql(f"drop role {ident(base)}")


# --- Commands ---------------------------------------------------------------


def now():
    return datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)


@contextlib.contextmanager
def alone(name):
    os.makedirs(LOCKS, mode=0o700, exist_ok=True)
    with open(os.path.join(LOCKS, f"{name}.lock"), "w") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        yield


def is_preview_of(app, preview):
    namespace = get("namespace", preview)
    if not namespace:
        return None
    if (namespace["metadata"].get("labels") or {}).get(PREVIEW_OF) != app:
        raise Failed(f"namespace '{preview}' is not a preview of '{app}'", 2)
    return namespace


def allowed(app):
    config = get("configmap", ALLOWED, "-n", app)
    text = ((config or {}).get("data") or {}).get("copy.json")
    if not text:
        raise Failed(
            f"the live deploy of {app} does not allow copies of its data. Set `app.previewData = \"copy\"` in deploy.nix"
            " and deploy the default branch first",
            3,
        )
    return json.loads(text)


def live_instance(app):
    database = get("databases.kinda.rocks", f"{app}-db", "-n", app)
    if not database:
        raise Failed(f"{app} has no Database {app}-db")
    return database["spec"]["instance"]


def wipe(app, preview):
    """Everything that holds or uses data. The deploy that follows makes it again."""
    say(f"removing the data of {preview}")
    kubectl("delete", "deployments", "--all", "-n", preview, "--timeout=120s")
    if items("pods", "-n", preview):
        kubectl("wait", "--for=delete", "pod", "--all", "-n", preview, "--timeout=120s")
    if items("databases.kinda.rocks", "-n", preview):
        # db-operator drops the database and its user before the object goes.
        kubectl("delete", "databases.kinda.rocks", "--all", "-n", preview, "--timeout=180s")
    kubectl("delete", "pvc", "--all", "-n", preview, "--timeout=120s")
    kubectl("annotate", "namespace", preview, f"{COPIED_AT}-")
    drop_volumes(preview)


def copy(app, preview, fresh):
    with alone(preview):
        namespace = is_preview_of(app, preview)
        if namespace is None:
            raise Failed(f"preview namespace '{preview}' does not exist", 2)
        what = allowed(app)
        at = (namespace["metadata"].get("annotations") or {}).get(COPIED_AT)
        server = Postgres(live_instance(app)) if what.get("postgres") else None
        if fresh:
            if server:
                # First, because it takes longest and can fail: the preview
                # runs on meanwhile, and keeps what it has when it does.
                with alone(f"{app}.prepared"):
                    server.prepare(app, pg_name(f"{app}-{app}-db"), True)
            wipe(app, preview)
        elif at:
            say(f"{preview} keeps its copy from {at}")
            return {"copied_at": at, "kept": True}
        elif items("pvc", "-n", preview) or items("databases.kinda.rocks", "-n", preview):
            say(f"{preview} has data of its own, from before copies were allowed. Ask for a fresh copy to replace it")
            return {"copied_at": None, "kept": True}

        result = {"kept": False, "postgres": None, "volumes": []}
        times = [now()]
        if server:
            with alone(f"{app}.prepared"):
                base, prepared_at = server.prepare(app, pg_name(f"{app}-{app}-db"), False)
                times.append(prepared_at)
                result["postgres"] = server.clone(base, pg_name(f"{preview}-{preview}-db"), prepared_at)
        for volume in what.get("volumes", []):
            named = f"{preview}-data" if volume.get("perApp") else volume["claim"]
            done = copy_volume(app, preview, volume["claim"], named)
            if done:
                result["volumes"].append(done)
        # The oldest part tells how old the data is.
        result["copied_at"] = min(times).isoformat().replace("+00:00", "Z")
        kubectl("annotate", "namespace", preview, "--overwrite", f"{COPIED_AT}={result['copied_at']}")
        return result


def release(app, preview):
    with alone(preview):
        if get("namespace", preview):
            raise Failed(f"namespace '{preview}' still exists", 2)
        drop_volumes(preview)
        if not get("databases.kinda.rocks", f"{app}-db", "-n", app):
            return {"released": True}
        server = Postgres(live_instance(app))
        # db-operator dropped it with the namespace, unless the deploy never came
        # as far as its Database.
        server.drop_copy(pg_name(f"{preview}-{preview}-db"))
        with alone(f"{app}.prepared"):
            if not items("namespaces", "-l", f"{PREVIEW_OF}={app}"):
                server.drop_prepared(app)
        return {"released": True}


def main(args):
    fresh = "--fresh" in args
    args = [a for a in args if a != "--fresh"]
    if len(args) != 3 or args[0] not in ("copy", "release"):
        raise Failed("Usage: preview-data.py copy <app> <preview> [--fresh] | release <app> <preview>", 2)
    command, app, preview = args
    if not preview.startswith(f"{app}-rev-"):
        raise Failed(f"'{preview}' is not a preview of '{app}'", 2)
    print(json.dumps(copy(app, preview, fresh) if command == "copy" else release(app, preview)))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Failed as failure:
        say(f"ERROR: {failure}")
        sys.exit(failure.code)
