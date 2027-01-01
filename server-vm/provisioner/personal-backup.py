#!/usr/bin/env python3
"""Backups of what personal apps store (personal-app.sh), made by the node itself.

  push-personal-backup run                     all of them, as the timer does
  push-personal-backup list [ID]               what is in the store, or the backups of one app
  push-personal-backup restore APP [--at BACKUP] [--volume CLAIM] [--from ID]

Runs as root. Nothing of it is in an app's namespace, so neither a pod nor a deploy
key meets a key of the store. Each app has a restic repository of its own, called
<app>.<uid of its namespace>: an app that is deleted and made again under the same
name does not see the backups of the old one. The password of a repository is made
from the main password and that name, so it opens this one only, and whoever has the
main password needs nothing else from this machine (docs/guide.md).

What the apps store is the work of strangers. It is only read from a read-only
snapshot of btrfs: nobody can swap a directory for a symbolic link while restic
walks through it, and databases are as they would be after a power cut. Without such
a snapshot there is no backup, and no other way that reads the live files.

An app that is too large, too slow or breaks restic gets no new backup itself, and
the next one's turn comes. How it went is in the ConfigMap `push-personal-backups` in
`kube-system`, for whoever watches the cluster, and in the exit code.
"""

import argparse
import contextlib
import datetime
import fcntl
import hmac
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

LABEL = "push.slopkit.dev/personal"
REPOSITORY = "push.slopkit.dev/repository"
ID = re.compile(r"p-[a-z0-9-]{1,61}\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
DIRECTORY = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,250}")
TO = re.compile(r"s3:(https?://[A-Za-z0-9.:-]+)/([a-z0-9][a-z0-9.-]+(?:/[A-Za-z0-9._-]+)*)")

# As the other backups of a cluster with k8up have it.
KEEP = ["--keep-last=3", "--keep-daily=7", "--keep-weekly=4"]
# One app's share of the store, as a multiple of `size`. Three backups always fit.
SHARE = 3
WEEK = 7 * 24 * 3600
# btrfs shows this inode where another subvolume was. A snapshot does not have it.
LEFT_OUT = 2


class Failed(Exception):
    """Something in our own words. Never what an app has written, such as a file's name."""


def now():
    return datetime.datetime.now(datetime.UTC)


def text(when):
    return when.strftime("%Y-%m-%dT%H:%M:%SZ")


def age(stamp):
    if not stamp:
        return float("inf")
    return (now() - datetime.datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%S%z")).total_seconds()


def say(what):
    print(what, flush=True)


class Budget:
    """The time that one app has."""

    def __init__(self, minutes):
        self.minutes = minutes
        self.end = time.monotonic() + minutes * 60

    def left(self):
        left = self.end - time.monotonic()
        if left <= 0:
            raise Failed(f"it takes longer than {self.minutes} minutes")
        return left


def call(command, budget, env=None, cwd=None, ok=(0,)):
    """Runs it with all its children, for as long as the budget lasts. Gives the exit code and its output."""
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        child = subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=out, stderr=err, cwd=cwd, start_new_session=True,
            env={"PATH": os.environ["PATH"], "HOME": "/var/empty", **(env or {})},
        )
        try:
            code = child.wait(budget.left())
        except BaseException as e:
            # Also when this program is told to stop. restic takes its lock away.
            with contextlib.suppress(ProcessLookupError, subprocess.TimeoutExpired):
                os.killpg(child.pid, signal.SIGTERM)
                child.wait(20)
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGKILL)
            child.wait()
            if isinstance(e, subprocess.TimeoutExpired):
                raise Failed(f"it takes longer than {budget.minutes} minutes") from None
            raise
        out.seek(0)
        if code not in ok:
            err.seek(max(0, err.seek(0, os.SEEK_END) - 1500))
            # It may name files of the app, so it is for this machine's log only.
            tail = err.read().decode(errors="replace")
            say("  " + "".join(c if c.isprintable() else "?" for c in tail))
            raise Failed(f"{os.path.basename(command[0])} {code}")
        return code, out.read()


def rooted(command, *may):
    """Root without the rights of root, but for these."""
    return ["setpriv", "--no-new-privs", "--inh-caps=-all", "--bounding-set=-all," + ",".join("+" + m for m in may), *command]


class Cluster:
    def __init__(self, settings):
        self.env = {"KUBECONFIG": settings["kubeconfig"]}

    def get(self, kind, *more):
        out = call(["kubectl", "get", kind, *more, "--output=json", "--request-timeout=60s"], Budget(3), self.env)[1]
        return json.loads(out)["items"]

    def tell(self, name, data):
        """The reports, for whoever watches the cluster."""
        thing = {"apiVersion": "v1", "kind": "ConfigMap", "data": data}
        thing["metadata"] = {"name": name, "namespace": "kube-system", "labels": {"app.kubernetes.io/managed-by": "push"}}
        with tempfile.NamedTemporaryFile("w", suffix=".json") as file:
            json.dump(thing, file)
            file.flush()
            call(
                ["kubectl", "apply", "--server-side", "--force-conflicts", "--field-manager=push-personal-backup", "-f", file.name],
                Budget(3), self.env,
            )


class App:
    def __init__(self, space):
        self.name = space["metadata"]["name"]
        self.uid = space["metadata"]["uid"]
        self.id = f"{self.name}.{self.uid}"
        self.repository = space["metadata"].get("annotations", {}).get(REPOSITORY, "")
        # Claim to directory.
        self.volumes = {}
        self.problem = None


def apps_of(cluster, volumes):
    """The personal apps, and the directories of their volumes below `volumes`.

    The names come from the cluster's own objects, which a deploy key cannot write.
    They are checked all the same: root is about to read what they say.
    """
    apps = {}
    for space in cluster.get("namespaces", f"--selector={LABEL}=true"):
        app = App(space)
        if space["metadata"].get("deletionTimestamp") or not ID.fullmatch(app.id):
            continue
        apps[app.name] = app
    disks = {disk["metadata"]["name"]: disk for disk in cluster.get("persistentvolumes")}
    for claim in cluster.get("persistentvolumeclaims", "--all-namespaces"):
        app = apps.get(claim["metadata"]["namespace"])
        # One that is being deleted counts: its pod may go on writing for months.
        if app is None:
            continue
        if not claim["spec"].get("volumeName"):
            # Nothing is stored before a pod uses it.
            continue
        disk = disks.get(claim["spec"]["volumeName"], {"spec": {}})
        name = claim["metadata"]["name"]
        spec = disk["spec"]
        path = (spec.get("hostPath") or spec.get("local") or {}).get("path", "")
        if (spec.get("claimRef") or {}).get("uid") != claim["metadata"]["uid"]:
            app.problem = "a volume belongs to another claim"
        elif os.path.dirname(path) != volumes or not DIRECTORY.fullmatch(os.path.basename(path)):
            app.problem = f"a volume is not in {volumes}"
        else:
            app.volumes[name] = os.path.basename(path)
    return apps


class Snapshot:
    """All volumes as they are at one moment, read-only, for as long as the `with` lasts."""

    def __init__(self, volumes, place):
        self.volumes, self.place = os.path.realpath(volumes), place

    def remove(self):
        if os.path.lexists(self.at):
            call(["btrfs", "subvolume", "delete", self.at], Budget(10))

    def __enter__(self):
        # The subvolume that has the volumes: btrfs gives its root this inode.
        top = self.volumes
        while os.stat(top).st_ino != 256:
            if top == "/" or os.path.ismount(top):
                raise Failed(f"{self.volumes} is not on btrfs, and only its snapshots are safe to read")
            top = os.path.dirname(top)
        # Always the same path, by which restic finds what it knows already.
        self.at = os.path.join(self.place, "now")
        self.remove()
        try:
            call(["btrfs", "subvolume", "snapshot", "-r", top, self.at], Budget(10))
        except Failed as e:
            raise Failed(f"no snapshot of {top}: {e}") from None
        inside = os.path.join(self.at, os.path.relpath(self.volumes, top))
        if not os.path.isdir(inside):
            self.remove()
            raise Failed(f"the snapshot of {top} lacks {self.volumes}")
        return inside

    def __exit__(self, *_):
        self.remove()


def below(top):
    """All that is in there, each with its lstat. Follows no symbolic link."""
    todo = [(os.fsencode(top), b"")]
    while todo:
        path = os.path.join(*todo.pop())
        with os.scandir(path) as entries:
            for entry in entries:
                about = entry.stat(follow_symlinks=False)
                yield entry, about
                if stat.S_ISDIR(about.st_mode):
                    # Not the whole path: with 500,000 of 4 KB an app would take all
                    # the memory of this program, and with it everybody's backup.
                    todo.append((path, entry.name))


def measure(base, directories, limits, budget):
    """Refuses what is too large before restic touches it. Stops counting at the limit."""
    files = size = 0
    try:
        for name in directories:
            path = os.path.join(base, name)
            about = os.lstat(path)
            if not stat.S_ISDIR(about.st_mode):
                raise Failed("a volume is no directory")
            if about.st_ino == LEFT_OUT:
                raise Failed("a volume is a subvolume of btrfs, which a snapshot leaves out")
            for entry, about in below(path):
                files += 1
                if files > limits["files"]:
                    raise Failed(f"it has more than {limits['files']} files")
                if files % 1000 == 0:
                    budget.left()
                if stat.S_ISDIR(about.st_mode):
                    if about.st_ino == LEFT_OUT:
                        raise Failed("it has a subvolume of btrfs inside, which a snapshot leaves out")
                else:
                    # What a file says it has, holes included: restic reads those too.
                    size += about.st_size
                # An empty file can have megabytes of these, and restic saves them.
                for more in os.listxattr(entry.path, follow_symlinks=False):
                    size += len(more) + len(os.getxattr(entry.path, more, follow_symlinks=False))
                if size > limits["megabytes"] * 1_000_000:
                    raise Failed(f"it has more than {limits['megabytes']} MB")
    except OSError as e:
        # Such as a path that is longer than Linux takes.
        raise Failed(f"it cannot be read: {e.strerror}") from None
    return files, size


class Store:
    def __init__(self, settings):
        where = TO.fullmatch(settings["to"])
        if not where:
            raise Failed("`to` is not s3:https://<host>/<bucket>")
        self.to = settings["to"]
        self.bucket = where[2]

        def secret(name):
            try:
                with open(settings[name]) as file:
                    return file.read().strip()
            except OSError as e:
                raise Failed(f"{name}: {e.strerror}") from None

        self.main = secret("passwordFile")
        if len(self.main) < 32:
            raise Failed("the main password is shorter than 32 characters")
        key, word = secret("keyFile"), secret("secretFile")
        self.restic_env = {
            "AWS_ACCESS_KEY_ID": key, "AWS_SECRET_ACCESS_KEY": word, "AWS_DEFAULT_REGION": settings["region"],
            "GOMAXPROCS": "2", "TMPDIR": tempfile.gettempdir(),
        }
        self.rclone_env = {
            "RCLONE_CONFIG": "/dev/null",
            "RCLONE_CONFIG_STORE_TYPE": "s3", "RCLONE_CONFIG_STORE_PROVIDER": "Other",
            "RCLONE_CONFIG_STORE_ENDPOINT": where[1], "RCLONE_CONFIG_STORE_REGION": settings["region"],
            "RCLONE_CONFIG_STORE_ACCESS_KEY_ID": key, "RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY": word,
            "RCLONE_CONFIG_STORE_NO_CHECK_BUCKET": "true",
        }
        for env in (self.restic_env, self.rclone_env):
            if "SSL_CERT_FILE" in os.environ:
                env["SSL_CERT_FILE"] = os.environ["SSL_CERT_FILE"]

    def password(self, id):
        return hmac.digest(self.main.encode(), id.encode(), "sha256").hex()

    def restic(self, id, budget, *args, may=("dac_read_search",), **more):
        if not ID.fullmatch(id):
            raise Failed("no such app")
        env = {**self.restic_env, "RESTIC_PASSWORD": self.password(id), "RESTIC_REPOSITORY": f"{self.to}/{id}"}
        # No cache: nothing of an app stays on the machine, or fills its disk.
        command = ["restic", "--quiet", "--no-cache", "--option=s3.bucket-lookup=path", *args]
        return call(rooted(command, *may), budget, env, **more)

    def rclone(self, command, budget, id="", *more):
        quick = ["--contimeout=15s", "--timeout=60s", "--retries=2", "--low-level-retries=3"]
        path = f"store:{self.bucket}" + (f"/{id}" if id else "")
        return call(["rclone", command, path, *quick, *more], budget, self.rclone_env)[1]

    def ids(self, budget=None):
        """What is in the store. Also how we learn that it answers and knows our key."""
        try:
            said = self.rclone("lsf", budget or Budget(5), "", "--dirs-only").decode()
        except Failed as e:
            raise Failed(f"the store does not answer, or not to this key ({e})") from None
        return [line.rstrip("/") for line in said.splitlines() if ID.fullmatch(line.rstrip("/"))]

    def size(self, id, budget):
        return json.loads(self.rclone("size", budget, id, "--json"))["bytes"]

    def erase(self, id):
        if not ID.fullmatch(id):
            raise Failed("no such app")
        self.rclone("purge", Budget(30), id)


def save(store, app, base, limits, budget):
    measure(base, app.volumes.values(), limits, budget)
    # First, because the machine may have gone off halfway, and with such a lock
    # nothing else works. One that somebody holds stays.
    code, _ = store.restic(app.id, budget, "unlock", ok=(0, 10))
    if code == 10:
        store.restic(app.id, budget, "init")
    tags = [f"--tag=claim:{claim}={where}" for claim, where in sorted(app.volumes.items())]
    if re.fullmatch(r"[A-Za-z0-9._/-]+", app.repository):
        tags.append(f"--tag=repository:{app.repository}")
    # An older one is found by the host: its directories may be others.
    code, _ = store.restic(
        app.id, budget, "backup", "--one-file-system", "--no-scan", "--group-by=host", f"--host={app.name}", *tags,
        "--", *sorted(app.volumes.values()), cwd=base, ok=(0, 3),
    )
    if code == 3:
        raise Failed("some of its files could not be read, and the rest is saved")


def tidy(store, app, entry, limits, budget):
    """Takes away old backups, and what broken ones left. Looks at the rest once a week."""
    forget = ["forget", "--group-by="]
    store.restic(app.id, budget, "unlock")
    store.restic(app.id, budget, *forget, *KEEP)
    share = SHARE * limits["megabytes"] * 1_000_000
    full = store.size(app.id, budget) > share
    if full or entry["problem"] or age(entry.get("pruned")) > WEEK:
        store.restic(app.id, budget, "prune")
        entry["pruned"] = text(now())
        full = full and store.size(app.id, budget) > share
    entry["note"] = None
    if full:
        store.restic(app.id, budget, *forget, f"--keep-last={SHARE}")
        store.restic(app.id, budget, "prune", "--max-unused=0")
        entry["note"] = f"it changes so much that only the last {SHARE} backups fit into its {share // 1_000_000} MB"
    if age(entry.get("checked")) > WEEK:
        try:
            store.restic(app.id, budget, "check", "--read-data-subset=10%")
        except Failed as e:
            raise Failed(f"its backups are damaged ({e})") from None
        entry["checked"] = text(now())


class Reports:
    """What we know of each app. The file is ours, and the ConfigMap is a copy."""

    def __init__(self, settings, cluster):
        self.file = os.path.join(settings["state"], "apps.json")
        self.cluster = cluster
        self.apps = {}
        if os.path.exists(self.file):
            with open(self.file) as file:
                self.apps = json.load(file)

    def write(self, problem=None):
        new = self.file + ".new"
        with open(new, "w") as file:
            json.dump(self.apps, file, indent=1)
            file.flush()
            os.fsync(file.fileno())
        os.replace(new, self.file)
        whole = {"name": "the store", "at": text(now()), "problem": problem}
        self.cluster.tell(
            "push-personal-backups",
            {"all": json.dumps(whole), **{id: json.dumps(entry, sort_keys=True) for id, entry in self.apps.items()}},
        )


def one(store, reports, app, base, limits, minutes):
    entry = reports.apps.setdefault(app.id, {"name": app.name, "saved": None, "note": None})
    entry.update(repository=app.repository, gone=None, at=text(now()), problem=app.problem)
    if not app.volumes and not app.problem:
        say(f"{app.name}: stores nothing")
        return
    began = time.monotonic()
    try:
        if app.problem:
            raise Failed(app.problem)
        known = entry["saved"] is not None
        have = app.id in store.ids()
        save(store, app, base, limits, Budget(minutes))
        entry["saved"] = text(now())
        if known and not have:
            entry["problem"] = "its older backups are no longer in the store, and a new one is made"
    except Failed as e:
        entry["problem"] = str(e)
    except Exception as e:
        entry["problem"] = f"the program broke: {type(e).__name__}"
    try:
        if app.id in store.ids():
            tidy(store, app, entry, limits, Budget(minutes / 2))
    except Failed as e:
        entry["problem"] = entry["problem"] or f"old backups are still there: {e}"
    except Exception as e:
        entry["problem"] = entry["problem"] or f"the program broke: {type(e).__name__}"
    say(f"{app.name}: {entry['problem'] or 'saved'} ({time.monotonic() - began:.0f} s)")


def erase_gone(store, reports, apps, days):
    """The backups of an app outlive it by this many days."""
    alive = {app.id for app in apps.values()}
    for id, entry in list(reports.apps.items()):
        if id in alive:
            continue
        entry["gone"] = entry.get("gone") or text(now())
        # Whoever watches looks at new reports only.
        entry.update(at=text(now()), problem=None)
        gone = datetime.datetime.strptime(entry["gone"], "%Y-%m-%dT%H:%M:%S%z")
        entry["note"] = f"it was deleted, and its backups go after {gone + datetime.timedelta(days=days):%Y-%m-%d}"
        if age(entry["gone"]) <= days * 24 * 3600:
            continue
        try:
            if id in store.ids():
                store.erase(id)
            del reports.apps[id]
            say(f"{id}: erased, {days} days after the app")
        except Failed as e:
            entry["problem"] = f"its backups could not be erased: {e}"


def run(settings):
    cluster = Cluster(settings)
    reports = Reports(settings, cluster)
    try:
        store = Store(settings)
        store.ids()
        apps = apps_of(cluster, settings["volumes"])
        # Whoever waits longest is first, so a slow one delays nobody twice.
        turn = sorted(apps.values(), key=lambda a: (reports.apps.get(a.id, {}).get("saved") or "", a.name))
        if any(app.volumes or app.problem for app in turn):
            with Snapshot(settings["volumes"], settings["snapshots"]) as base:
                for app in turn:
                    one(store, reports, app, base, settings["limits"], settings["limits"]["minutes"])
                    # When the cluster does not answer just now, the next one's turn comes all the same.
                    with contextlib.suppress(Failed):
                        reports.write()
        erase_gone(store, reports, apps, settings["days"])
    except Failed as e:
        say(f"no backups: {e}")
        reports.write(str(e))
        return 1
    reports.write()
    return 1 if any(entry["problem"] for entry in reports.apps.values()) else 0


def listing(settings, id):
    store = Store(settings)
    if id:
        say(store.restic(id, Budget(10), "snapshots")[1].decode())
        return 0
    known = Reports(settings, None).apps
    for each in sorted(set(store.ids()) | set(known)):
        entry = known.get(each, {})
        words = [f"last {entry['saved']}" if entry.get("saved") else "not known here", entry.get("problem"), entry.get("note")]
        say("  ".join([each, entry.get("repository", ""), "; ".join(w for w in words if w)]))
    return 0


def busy(cluster, name):
    return [p for p in cluster.get("pods", f"--namespace={name}") if p["status"].get("phase") not in ("Succeeded", "Failed")]


def restore(settings, name, at, only, source):
    store, cluster, volumes = Store(settings), Cluster(settings), settings["volumes"]
    app = apps_of(cluster, volumes).get(name)
    if app is None:
        raise Failed(f"there is no personal app {name}")
    if app.problem:
        raise Failed(app.problem)
    if busy(cluster, name):
        raise Failed(f"it runs. Stop it first: kubectl -n {name} scale deployment --all --replicas=0")
    source = source or app.id
    budget = Budget(12 * 60)
    backups = json.loads(store.restic(source, budget, "snapshots", "--json", "--no-lock")[1]) or []
    backups = [b for b in backups if at is None or (len(at) >= 8 and b["id"].startswith(at))]
    if not backups:
        raise Failed("there is no such backup")
    backup = max(backups, key=lambda b: datetime.datetime.fromisoformat(b["time"]))
    tags = dict(tag.split(":", 1) for tag in backup.get("tags", []))
    claims = dict(tag.removeprefix("claim:").split("=", 1) for tag in backup.get("tags", []) if tag.startswith("claim:"))
    if tags.get("repository") != app.repository:
        raise Failed(f"that backup is of {tags.get('repository')}, and {name} is of {app.repository}")
    wanted = [only] if only else sorted(app.volumes)
    for claim in wanted:
        if claim not in app.volumes or not DIRECTORY.fullmatch(claims.get(claim, "")):
            raise Failed(f"volume {claim}: the app has {sorted(app.volumes)}, the backup has {sorted(claims)}")
    if not wanted:
        raise Failed("the app has no volume. Deploy it first")

    stamp = now().strftime("%Y%m%d-%H%M%S")
    may = ("dac_read_search", "dac_override", "chown", "fowner", "fsetid", "setfcap", "mknod")
    ready = []
    try:
        for claim in wanted:
            live = os.path.join(volumes, app.volumes[claim])
            # Beside it, where only root gets to, and on the same disk. Not called
            # `pvc-...`: somebody may clean up those that no volume knows.
            room = tempfile.mkdtemp(prefix=f"new-{stamp}.", dir=volumes)
            old = os.path.join(volumes, f"before-{stamp}.{app.volumes[claim]}")
            ready.append((claim, live, room, old))
            store.restic(source, budget, "restore", f"{backup['id']}:/{claims[claim]}", f"--target={room}", "--no-lock", may=may)
            no_devices(room)
            was = os.lstat(live)
            os.chown(room, was.st_uid, was.st_gid)
            os.chmod(room, stat.S_IMODE(was.st_mode))
    except BaseException:
        for _, _, room, _ in ready:
            shutil.rmtree(room, ignore_errors=True)
        raise
    for claim, live, room, old in ready:
        os.rename(live, old)
        os.rename(room, live)
        say(f"{claim}: as of {backup['time'][:19]}Z. What was there is in {old}")
    if busy(cluster, name):
        say("Somebody started it meanwhile. Its pods still have the old files until they start again.")
    say(f"Start it: kubectl -n {name} scale deployment --all --replicas=1. When all is well, remove the old files.")
    return 0


def no_devices(room):
    """An app cannot make a device, so one in its backup is nothing it needs."""
    for entry, about in below(room):
        if stat.S_ISCHR(about.st_mode) or stat.S_ISBLK(about.st_mode):
            os.unlink(entry.path)


@contextlib.contextmanager
def alone(settings):
    with open(os.path.join(settings["snapshots"], "lock"), "w") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Failed("another backup or restore runs") from None
        yield


def main():
    parser = argparse.ArgumentParser(prog="push-personal-backup")
    what = parser.add_subparsers(dest="what", required=True)
    what.add_parser("run", help="make backups of all personal apps")
    what.add_parser("list", help="what is in the store").add_argument("id", nargs="?")
    back = what.add_parser("restore", help="put a backup in the place of what an app stores")
    back.add_argument("app")
    back.add_argument("--at", metavar="BACKUP", help="its id in `list ID`, and the last one without this")
    back.add_argument("--volume", metavar="CLAIM", help="this volume only")
    back.add_argument("--from", dest="source", metavar="ID", help="an older app of the same repository, from `list`")
    args = parser.parse_args()
    # So that `with` and `finally` still clean up, also when the terminal goes away.
    for end in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(end, lambda number, _: sys.exit(128 + number))
    with open(os.environ["PUSH_PERSONAL_BACKUP"]) as file:
        settings = json.load(file)
    try:
        if args.what == "list":
            return listing(settings, args.id)
        with alone(settings):
            if args.what == "run":
                return run(settings)
            return restore(settings, args.app, args.at, args.volume, args.source)
    except Failed as e:
        print(f"push-personal-backup: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
