"""Run by test/personal-backup.sh."""

import contextlib
import glob
import importlib.util
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import tracemalloc
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
spec = importlib.util.spec_from_file_location("backup", os.path.join(ROOT, "server-vm/provisioner/personal-backup.py"))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)

VOLUMES = "/home/k3s/storage"
LIMITS = {"files": 50, "megabytes": 1}


def uid(i):
    return f"00000000-0000-0000-0000-{i:012d}"


class Cluster:
    """Two apps with a volume each, and whatever a test makes of it."""

    def __init__(self):
        self.said = None
        self.spaces = [{"metadata": {"name": f"p-{n}", "uid": uid(i), "annotations": {backup.REPOSITORY: f"a.example/{n}"}}} for i, n in enumerate("ab")]
        self.claims = [
            {"metadata": {"name": "data", "namespace": f"p-{n}", "uid": uid(10 + i)}, "spec": {"volumeName": f"pv-{n}"}} for i, n in enumerate("ab")
        ]
        self.disks = [
            {"metadata": {"name": f"pv-{n}"}, "spec": {"hostPath": {"path": f"{VOLUMES}/pvc-{n}"}, "claimRef": {"uid": uid(10 + i)}}}
            for i, n in enumerate("ab")
        ]

    def get(self, kind, *_):
        return {"namespaces": self.spaces, "persistentvolumeclaims": self.claims, "persistentvolumes": self.disks}[kind]

    def tell(self, _, data):
        self.said = {key: json.loads(value) for key, value in data.items()}


class Store:
    def __init__(self, *ids):
        self.have, self.erased, self.broken = list(ids), [], False

    def ids(self):
        return self.have

    def erase(self, id):
        if self.broken:
            raise backup.Failed("rclone 1")
        self.erased.append(id)


def refuses(case, words, what, *args):
    with case.assertRaises(backup.Failed) as no:
        what(*args)
    case.assertIn(words, str(no.exception))


class Tests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = folder.name
        quiet = contextlib.redirect_stdout(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)

    def test_time_runs_out_for_all_children(self):
        began = time.monotonic()
        mark = f"{os.getpid()}.5"
        refuses(self, "longer than 0.01 minutes", backup.call, ["sh", "-c", f"(trap '' TERM; sleep {mark}) & sleep {mark}"], backup.Budget(0.01))
        self.assertLess(time.monotonic() - began, 40)
        left = []
        for path in glob.glob("/proc/[0-9]*/cmdline"):
            with contextlib.suppress(OSError), open(path, "rb") as line:
                if line.read() == f"sleep\0{mark}\0".encode():
                    left.append(path)
        self.assertEqual(left, [])

    def test_a_command_gets_only_the_environment_meant_for_it(self):
        os.environ["SECRET_OF_ROOT"] = "x"
        said = backup.call(["env"], backup.Budget(1), {"ONE": "1"})[1].decode()
        self.assertIn("ONE=1", said)
        self.assertNotIn("SECRET_OF_ROOT", said)

    def test_an_error_says_nothing_of_the_app(self):
        with self.assertRaises(backup.Failed) as no:
            backup.call(["sh", "-c", "echo 'a\x1b[2Jfile' >&2; exit 7"], backup.Budget(1))
        self.assertEqual(str(no.exception), "sh 7")

    def test_volumes(self):
        cluster = Cluster()
        apps = backup.apps_of(cluster, VOLUMES)
        self.assertEqual({a.name: a.volumes for a in apps.values()}, {"p-a": {"data": "pvc-a"}, "p-b": {"data": "pvc-b"}})
        self.assertEqual(apps["p-a"].id, f"p-a.{uid(0)}")
        # Whatever a volume says, only a directory right below the place is read.
        for path in ("/etc", "/", "", f"{VOLUMES}", f"{VOLUMES}/", f"{VOLUMES}/..", f"{VOLUMES}/.", f"{VOLUMES}/../x", f"{VOLUMES}/a/b", f"{VOLUMES}/-x", f"{VOLUMES}/a\nb"):
            cluster = Cluster()
            cluster.disks[0]["spec"]["hostPath"]["path"] = path
            apps = backup.apps_of(cluster, VOLUMES)
            self.assertIn("not in", apps["p-a"].problem or "", path)
            self.assertEqual((apps["p-a"].volumes, apps["p-b"].problem), ({}, None))
        cluster = Cluster()
        cluster.claims[0]["spec"]["volumeName"] = "pv-b"
        self.assertIn("another claim", backup.apps_of(cluster, VOLUMES)["p-a"].problem)
        cluster.claims[0]["spec"]["volumeName"] = "pv-gone"
        self.assertIsNotNone(backup.apps_of(cluster, VOLUMES)["p-a"].problem)
        # While a pod uses it, one that somebody deleted stays, and so does what it stores.
        cluster = Cluster()
        cluster.claims[0]["metadata"]["deletionTimestamp"] = "2027-01-01T00:00:00Z"
        self.assertEqual(backup.apps_of(cluster, VOLUMES)["p-a"].volumes, {"data": "pvc-a"})
        cluster.claims[0]["spec"] = {}
        self.assertEqual((backup.apps_of(cluster, VOLUMES)["p-a"].problem, backup.apps_of(cluster, VOLUMES)["p-a"].volumes), (None, {}))

    def measure(self):
        return backup.measure(self.dir, ["v"], LIMITS, backup.Budget(1))

    def test_what_is_too_large(self):
        volume = os.path.join(self.dir, "v")
        os.mkdir(volume)
        os.symlink("/", os.path.join(volume, "all"))
        os.symlink("/dev/zero", os.path.join(volume, "endless"))
        os.mkfifo(os.path.join(volume, "waits"))
        self.assertEqual(self.measure(), (3, len("/" + "/dev/zero")))
        with open(os.path.join(volume, "holes"), "wb") as file:
            file.truncate(2**40)
        refuses(self, "more than 1 MB", self.measure)
        os.unlink(os.path.join(volume, "holes"))
        for i in range(60):
            os.mkdir(os.path.join(volume, str(i)))
        refuses(self, "more than 50 files", self.measure)
        os.rename(volume, volume + "2")
        os.symlink("v2", volume)
        refuses(self, "no directory", self.measure)

    def test_attributes_count(self):
        file = os.path.join(self.dir, "v", "empty")
        os.mkdir(os.path.dirname(file))
        open(file, "w").close()
        # ext4 takes 4 KB for a file. btrfs, where the volumes are, takes megabytes.
        for i in range(2):
            os.setxattr(file, f"user.{i}", b"x" * 1000)
        files, size = self.measure()
        self.assertEqual(files, 1)
        self.assertGreater(size, 2000)
        small = {**LIMITS, "megabytes": 0.001}
        refuses(self, "more than 0.001 MB", backup.measure, self.dir, ["v"], small, backup.Budget(1))

    def test_long_paths_do_not_take_the_memory(self):
        place = os.open(self.dir, os.O_RDONLY)
        for name in ["v", *["d" * 200] * 17]:
            os.mkdir(name, dir_fd=place)
            inner = os.open(name, os.O_RDONLY, dir_fd=place)
            os.close(place)
            place = inner
        for i in range(5000):
            os.mkdir(str(i), dir_fd=place)
        os.close(place)
        tracemalloc.start()
        self.addCleanup(tracemalloc.stop)
        files, _ = backup.measure(self.dir, ["v"], {**LIMITS, "files": 9000}, backup.Budget(1))
        self.assertEqual(files, 5017)
        # Their paths alone are 17 MB.
        self.assertLess(tracemalloc.get_traced_memory()[1], 4_000_000)

    def test_a_subvolume_is_no_empty_volume(self):
        os.mkdir(os.path.join(self.dir, "v"))
        was = backup.LEFT_OUT
        self.addCleanup(setattr, backup, "LEFT_OUT", was)
        backup.LEFT_OUT = os.lstat(os.path.join(self.dir, "v")).st_ino
        refuses(self, "is a subvolume", self.measure)

    def test_live_files_are_never_read(self):
        def enter():
            with backup.Snapshot("/proc/sys/kernel", self.dir):
                self.fail("without a snapshot")

        refuses(self, "not on btrfs", enter)

    def reports(self, cluster):
        return backup.Reports({"state": self.dir}, cluster)

    def test_a_deleted_app_keeps_its_backups_for_a_while(self):
        cluster = Cluster()
        a, b = (f"p-{n}.{uid(i)}" for i, n in enumerate("ab"))
        reports, store = self.reports(cluster), Store(a, b)
        reports.apps = {id: {"name": id[:3], "at": "2026-12-31T21:00:00Z", "saved": "2026-12-31T21:00:00Z", "problem": None, "note": None} for id in (a, b)}
        del cluster.spaces[0]
        apps = backup.apps_of(cluster, VOLUMES)
        backup.erase_gone(store, reports, apps, 30)
        self.assertEqual((store.erased, set(reports.apps)), ([], {a, b}))
        self.assertIn("it was deleted", reports.apps[a]["note"])
        for days, erased in ((29, []), (31, [a])):
            reports.apps[a]["gone"] = backup.text(backup.now() - backup.datetime.timedelta(days=days))
            store.broken = days == 31
            backup.erase_gone(store, reports, apps, 30)
            if store.broken:
                self.assertIn("could not be erased", reports.apps[a]["problem"])
                # A watcher skips what was said days ago.
                self.assertLess(backup.age(reports.apps[a]["at"]), 60)
                store.broken = False
                backup.erase_gone(store, reports, apps, 30)
            self.assertEqual(store.erased, erased)
        self.assertEqual(set(reports.apps), {b})
        reports.write()
        self.assertEqual(set(cluster.said), {"all", b})
        self.assertEqual(self.reports(cluster).apps, reports.apps)

    def test_one_that_breaks_does_not_stop_the_next(self):
        cluster = Cluster()
        reports, store = self.reports(cluster), Store()
        seen = []

        def save(_store, app, *_):
            seen.append(app.name)
            if app.name == "p-a":
                raise ZeroDivisionError("a file's name")

        was, backup.save = backup.save, save
        self.addCleanup(setattr, backup, "save", was)
        for app in backup.apps_of(cluster, VOLUMES).values():
            backup.one(store, reports, app, self.dir, LIMITS, 1)
        self.assertEqual(seen, ["p-a", "p-b"])
        a, b = reports.apps.values()
        self.assertEqual((a["saved"], a["problem"]), (None, "the program broke: ZeroDivisionError"))
        self.assertTrue(b["saved"] and not b["problem"])

    def night(self, cluster, store):
        """The whole program, but for the snapshot and restic. Gives its exit code and who was saved."""
        saved = []
        for name, value in {
            "Cluster": lambda _: cluster, "Store": lambda _: store, "Snapshot": lambda *_: contextlib.nullcontext(self.dir),
            "save": lambda _, app, *more: saved.append(app.name),
        }.items():
            self.addCleanup(setattr, backup, name, getattr(backup, name))
            setattr(backup, name, value)
        return backup.run({"state": self.dir, "volumes": VOLUMES, "snapshots": self.dir, "limits": {**LIMITS, "minutes": 1}, "days": 30}), saved

    def test_a_volume_elsewhere_is_reported_also_when_there_is_no_other(self):
        cluster = Cluster()
        for disk in cluster.disks:
            disk["spec"]["hostPath"]["path"] = "/etc"
        self.assertEqual(self.night(cluster, Store()), (1, []))
        self.assertEqual([said["problem"] for id, said in cluster.said.items() if id != "all"], [f"a volume is not in {VOLUMES}"] * 2)

    def test_a_cluster_that_does_not_answer_for_a_moment(self):
        cluster = Cluster()
        tell, tries = cluster.tell, []

        def once(*args):
            tries.append(args)
            if len(tries) == 1:
                raise backup.Failed("kubectl 1")
            tell(*args)

        cluster.tell = once
        self.assertEqual(self.night(cluster, Store()), (0, ["p-a", "p-b"]))
        self.assertEqual(len(cluster.said), 3)

    def test_a_terminal_that_goes_away(self):
        settings = os.path.join(self.dir, "settings")
        with open(settings, "w") as file:
            json.dump({"snapshots": self.dir}, file)
        for end in (signal.SIGHUP, signal.SIGTERM):
            self.addCleanup(signal.signal, end, signal.getsignal(end))
        self.addCleanup(setattr, sys, "argv", sys.argv)
        self.addCleanup(setattr, backup, "restore", backup.restore)
        self.addCleanup(os.environ.pop, "PUSH_PERSONAL_BACKUP")
        os.environ["PUSH_PERSONAL_BACKUP"], sys.argv = settings, ["backup", "restore", "p-a"]
        cleaned = []

        def restore(*_):
            try:
                os.kill(os.getpid(), signal.SIGHUP)
                time.sleep(5)
            finally:
                cleaned.append(True)

        backup.restore = restore
        with self.assertRaises(SystemExit):
            backup.main()
        self.assertEqual(cleaned, [True])

    def test_the_store(self):
        settings = {"to": "s3:https://s3.example.com/personal/apps", "region": "r"}
        for name, value in (("passwordFile", "m" * 32), ("keyFile", "key"), ("secretFile", "word")):
            settings[name] = os.path.join(self.dir, name)
            with open(settings[name], "w") as file:
                file.write(value + "\n")
        store = backup.Store(settings)
        self.assertEqual(store.bucket, "personal/apps")
        a, b = f"p-a.{uid(0)}", f"p-a.{uid(1)}"
        self.assertNotEqual(store.password(a), store.password(b))
        # A change here makes every backup that exists unreadable.
        self.assertEqual(store.password(a), "92e1bf7db89ba24784ec54c42d31fe782ac1fa2ea167dd6077afddc57e6e85c6")
        for bad in ("", "..", "p-a", f"{a}/x", f"../{a}", f"{a}\n"):
            refuses(self, "no such app", store.erase, bad)
            refuses(self, "no such app", store.restic, bad, backup.Budget(1), "snapshots")
        with open(settings["passwordFile"], "w") as file:
            file.write("short")
        refuses(self, "shorter than 32", backup.Store, settings)
        os.unlink(settings["passwordFile"])
        refuses(self, "passwordFile: No such file", backup.Store, settings)


if __name__ == "__main__":
    unittest.main()
