"""Run by test/new-apps.sh."""

import http.server
import json
import os
import secrets
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import jwt
from cryptography.hazmat.primitives.asymmetric import ec

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SERVER = os.path.join(ROOT, "server-vm/provisioner/provision-server.py")
ORG = "01a2c119-bca9-7213-8da2-b3e2e0f76c09"
STATIC_TOKEN = "token-of-solomon-123456"

# Namespaces with their annotations and labels, and what else was applied.
KUBECTL = r'''#!/usr/bin/env python3
import fcntl, json, os, sys, yaml
args, stdin = sys.argv[1:], ""
if "-f" in args:
    stdin = sys.stdin.read()
line = " ".join(args)
with open(os.environ["CLUSTER"], "r+") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    cluster = json.load(f)
    spaces = cluster["namespaces"]
    if cluster.get("down"):
        sys.exit("The connection to the server was refused")
    if args[0] in ("create", "apply") and "-f" in args:
        for o in yaml.safe_load_all(stdin):
            meta = o["metadata"]
            cluster["applied"].append([args[0], o["kind"], meta.get("namespace", ""), meta["name"]])
            if o["kind"] == "Namespace":
                if args[0] == "create" and meta["name"] in spaces:
                    sys.exit("AlreadyExists")
                old = spaces.setdefault(meta["name"], {"labels": {}, "annotations": {}})
                old["labels"].update(meta.get("labels", {}))
                old["annotations"].update(meta.get("annotations", {}))
            elif o["kind"] == cluster.get("refuses"):
                sys.exit("the server could not do that")
    elif line.startswith("get namespace"):
        found = spaces.get(args[2])
        if found is None:
            sys.exit(0 if "--ignore-not-found" in args else 1)
        if "dev/repository" in line:
            print(args[2], found["annotations"].get("push.slopkit.dev/repository", ""), end="")
        elif "dev/managed" in line:
            print(found["labels"].get("push.slopkit.dev/managed", ""), end="")
    elif line.startswith("get ingress -A"):
        for space, hosts in cluster["ingresses"]:
            print(space, *hosts)
    elif line.startswith("get secret"):
        print("c2EtdG9rZW4=" if ".data.token" in line else "Q0E=", end="")
    elif line.startswith("config view"):
        print("Q0E=", end="")
    else:
        sys.exit("unexpected: kubectl " + line)
    f.seek(0)
    f.truncate()
    json.dump(cluster, f)
'''


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Pile:
    """Signs tokens as Pile does and says its public keys."""

    def __init__(self, port=0):
        self.key = ec.generate_private_key(ec.SECP256R1())
        # Another key has another name, or the service would trust its memory.
        self.kid = secrets.token_hex(8)
        public = json.loads(jwt.algorithms.ECAlgorithm.to_jwk(self.key.public_key()))
        keys = json.dumps({"keys": [{**public, "use": "sig", "alg": "ES256", "kid": self.kid}]}).encode()

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200 if self.path == "/.well-known/jwks.json" else 404)
                self.end_headers()
                self.wfile.write(keys)

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def token(self, key=..., algorithm="ES256", kid=None, **claims):
        now = int(time.time())
        claims = {
            "iss": self.url,
            "aud": "push-provisioner",
            "sub": "pile:new-app",
            "org": ORG,
            "repository": "links",
            "repository_id": "01a2c216-0000-7000-8000-000000000001",
            "app": "links",
            "hosts": ["links.slopkit.dev"],
            "iat": now,
            "exp": now + 120,
            **claims,
        }
        claims = {name: value for name, value in claims.items() if value is not None}
        return jwt.encode(claims, self.key if key is ... else key, algorithm=algorithm, headers={"kid": kid or self.kid})


class NewApps(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.pile = Pile()
        self.addCleanup(self.pile.close)
        self.port, self.new_port = free_port(), free_port()
        self.state = self.path("apps.json")
        os.mkdir(self.path("bin"))
        self.write("bin/kubectl", KUBECTL)
        os.chmod(self.path("bin/kubectl"), 0o755)
        self.write("admin.kubeconfig", "")
        self.write("tokens.json", json.dumps({"solomon": {"token": STATIC_TOKEN, "registry": "registry.example/solomon"}}))
        self.cluster(
            namespaces={
                "solomon": {"labels": {"push.slopkit.dev/managed": "true"}, "annotations": {}},
                "attic": {"labels": {}, "annotations": {}},
            },
            ingresses=[["attic", ["cache.slopkit.dev"]], ["garage", ["s3.slopkit.dev", "*.s3.slopkit.dev"]]],
            applied=[],
        )
        self.write(
            "new-apps.json",
            json.dumps(
                {
                    "host": "127.0.0.1",
                    "port": self.new_port,
                    "issuer": self.pile.url,
                    "audience": "push-provisioner",
                    "organisations": {ORG: "code.slopkit.dev/slopkit"},
                    "domains": ["slopkit.dev", "wito.dev", "techtailors.net"],
                    "state": self.state,
                }
            ),
        )
        self.process = None
        self.start()
        self.addCleanup(self.stop)

    def path(self, name):
        return os.path.join(self.dir.name, name)

    def write(self, name, text):
        with open(self.path(name), "w") as f:
            f.write(text)

    def cluster(self, **changes):
        try:
            with open(self.path("cluster.json")) as f:
                now = json.load(f)
        except FileNotFoundError:
            now = {}
        self.write("cluster.json", json.dumps({**now, **changes}))
        return {**now, **changes}

    def start(self):
        env = {
            **os.environ,
            "PATH": self.path("bin") + ":" + os.environ["PATH"],
            "CLUSTER": self.path("cluster.json"),
            "PUSH_PROVISION_TOKENS_FILE": self.path("tokens.json"),
            "PUSH_PROVISION_NEW_APPS": self.path("new-apps.json"),
            "PUSH_PROVISION_HOST": "127.0.0.1",
            "PUSH_PROVISION_PORT": str(self.port),
            "PUSH_ADMIN_KUBECONFIG": self.path("admin.kubeconfig"),
            "PUSH_API_SERVER": "https://cluster.example:6443",
            "PUSH_PRIVILEGED_APPS": "slopkit-rig",
        }
        with open(self.path("log"), "a") as log:
            self.process = subprocess.Popen([sys.executable, SERVER], env=env, stderr=log)
        for _ in range(100):
            try:
                if self.ask("/healthz", method="GET")[0] == self.ask("/healthz", method="GET", port=self.port)[0] == 200:
                    return
            except OSError:
                time.sleep(0.05)
        self.fail("does not start: " + self.log())

    def stop(self):
        self.process.terminate()
        self.process.wait()

    def log(self):
        with open(self.path("log")) as f:
            return f.read()

    def ask(self, path="/v1/apps", token=None, port=None, method="POST", body=b""):
        request = urllib.request.Request(
            f"http://127.0.0.1:{port or self.new_port}{path}", data=body if method == "POST" else None, method=method
        )
        if token:
            request.add_header("Authorization", f"Bearer {token}")
        try:
            with urllib.request.urlopen(request, timeout=30) as answer:
                return answer.status, json.load(answer)
        except urllib.error.HTTPError as answer:
            return answer.code, json.load(answer)

    def preview(self, app, token):
        """404 says that the token is good: there is no such preview."""
        body = {"app": app, "preview": app + "-rev-a"}
        return self.ask("/v1/preview/credential", token, self.port, body=json.dumps(body).encode())[0]

    def make(self, **claims):
        return self.ask(token=self.pile.token(**claims))

    def refused(self, status, words, **claims):
        code, answer = self.make(**claims)
        self.assertEqual((code, words in answer["error"]), (status, True), answer)

    def test_a_new_app(self):
        code, made = self.make()
        self.assertEqual((code, made["app"], made["created"]), (200, "links", True), made)
        self.assertIn("token: sa-token", made["kubeconfig"])
        self.assertIn("namespace: links", made["kubeconfig"])
        self.assertIn("server: https://cluster.example:6443", made["kubeconfig"])

        cluster = self.cluster()
        space = cluster["namespaces"]["links"]
        self.assertEqual(space["labels"]["pod-security.kubernetes.io/enforce"], "baseline")
        self.assertEqual(space["labels"]["push.slopkit.dev/managed"], "true")
        for wanted in (["Role", "links"], ["RoleBinding", "links"], ["RoleBinding", "garage"]):
            self.assertIn(wanted, [applied[1:3] for applied in cluster["applied"]])
        self.assertEqual({name for name, space in cluster["namespaces"].items() if space["annotations"]}, {"links"})

        # Its token makes previews at once, without a restart, and only its own.
        self.assertEqual(self.preview("links", made["token"]), 404)
        self.assertEqual(self.preview("solomon", made["token"]), 403)
        self.assertEqual(self.preview("solomon", STATIC_TOKEN), 404)
        self.assertEqual(self.preview("links", STATIC_TOKEN), 403)

        self.assertEqual(stat.S_IMODE(os.stat(self.state).st_mode), 0o600)
        with open(self.state) as f:
            self.assertEqual(json.load(f)["apps"]["links"]["registry"], "code.slopkit.dev/slopkit/links")
        for secret in (made["token"], "sa-token"):
            self.assertNotIn(secret, self.log())

    def test_the_same_request_again_and_after_a_restart(self):
        first = self.make()[1]
        again = self.make()[1]
        self.assertEqual(again, {**first, "created": False})
        self.stop()
        self.start()
        self.assertEqual(self.make()[1], {**first, "created": False})
        self.assertEqual(self.preview("links", first["token"]), 404)

    def test_many_at_once_make_one(self):
        with ThreadPoolExecutor(8) as pool:
            answers = list(pool.map(lambda _: self.make(), range(8)))
        self.assertEqual({code for code, _ in answers}, {200})
        self.assertEqual(len({made["token"] for _, made in answers}), 1)
        self.assertEqual(sum(made["created"] for _, made in answers), 1)

    def test_a_request_that_stopped_half_way_can_be_repeated(self):
        self.cluster(refuses="RoleBinding")
        self.assertEqual(self.make()[0], 500)
        self.assertFalse(os.path.exists(self.state))
        self.cluster(refuses=None)
        self.assertEqual(self.make()[0], 200)

    def test_tokens_that_do_not_count(self):
        now = int(time.time())
        stranger = ec.generate_private_key(ec.SECP256R1())
        for name, token in {
            "none": None,
            "no token": "nonsense",
            "a static one": STATIC_TOKEN,
            "expired": self.pile.token(exp=now - 60, iat=now - 180),
            "without an end": self.pile.token(exp=None),
            "another audience": self.pile.token(aud=f"{self.pile.url}/{ORG}"),
            "without an audience": self.pile.token(aud=None),
            "another issuer": self.pile.token(iss="https://pile.example.com"),
            "another key": self.pile.token(key=stranger),
            "an unknown key": self.pile.token(key=stranger, kid="two"),
            "a shared secret": self.pile.token(key="x" * 32, algorithm="HS256"),
            "unsigned": self.pile.token(key=None, algorithm="none"),
        }.items():
            with self.subTest(name):
                code, answer = self.ask(token=token)
                self.assertEqual(code, 401, answer)
        self.refused(403, "organisation", org="01a2c119-0000-7213-8da2-b3e2e0f76c09")
        self.refused(403, "not for new apps", sub=f"org:{ORG}:repo:1")
        self.refused(400, "repository_id", repository_id=None)
        self.assertEqual(self.cluster()["applied"], [])

    def test_names_that_somebody_has(self):
        self.refused(409, "exists already", app="solomon")
        self.refused(409, "in use on the cluster", app="attic")
        self.refused(409, "reserved", app="kube-system")
        self.refused(409, "special rights", app="slopkit-rig")
        self.refused(400, "-rev-", app="solomon-rev-mine")
        self.refused(400, "DNS-1123", app="Links")
        self.refused(400, "DNS-1123", app="--adopt")
        self.assertEqual(self.make()[0], 200)
        other = {"repository": "other", "repository_id": "01a2c216-0000-7000-8000-000000000002"}
        self.refused(409, "belongs to the repository 'links'", **other)
        # The namespace remembers when the state file is lost.
        self.stop()
        os.unlink(self.state)
        self.start()
        self.refused(409, "in use on the cluster", **other)
        self.assertEqual(self.make()[0], 200)

    def test_hosts_that_somebody_has(self):
        self.refused(409, "in use by 'attic'", hosts=["links.slopkit.dev", "cache.slopkit.dev"])
        self.refused(409, "in use by 'garage'", hosts=["links.s3.slopkit.dev"])
        for host in ("links.example.com", "slopkit.dev", "notslopkit.dev"):
            self.refused(409, "is not below", hosts=[host])
        for hosts in ("links.slopkit.dev", ["*.slopkit.dev"], ["Links.slopkit.dev"], ["links.slopkit.dev\n"], [1], None):
            self.refused(400, "hosts", hosts=hosts)
        self.assertEqual(self.cluster()["applied"], [])
        self.assertEqual(self.make(hosts=["links.wito.dev"])[0], 200)
        # Its own Ingress is no obstacle, and nobody else gets the name before there is one.
        self.refused(409, "meant for 'links'", app="other", hosts=["links.wito.dev"])
        self.cluster(ingresses=[["links", ["links.wito.dev"]]])
        self.assertEqual(self.make(hosts=["links.wito.dev"])[0], 200)

    def test_when_something_is_away(self):
        self.cluster(down=True)
        self.assertEqual(self.make()[0], 500)
        self.cluster(down=False)
        self.assertEqual(self.make()[0], 200)
        self.stop()
        self.pile.close()
        self.start()
        self.refused(503, "cannot read the keys")

    def test_the_port_serves_nothing_else(self):
        for path in ("/v1/preview/ensure", "/v1/images/import", "/v1/welcome/refresh", "/"):
            self.assertEqual(self.ask(path, STATIC_TOKEN, body=b"{}")[0], 404)
            self.assertEqual(self.ask(path, self.pile.token())[0], 404)
        self.assertEqual(self.ask("/v1/apps", method="GET")[0], 404)
        self.assertEqual(self.ask(token=self.pile.token(), body=b"x" * 70000)[0], 413)
        # And the old one makes no apps.
        self.assertEqual(self.ask(token=self.pile.token(), port=self.port)[0], 401)
        self.assertEqual(self.ask(token=STATIC_TOKEN, port=self.port)[0], 404)


if __name__ == "__main__":
    unittest.main(verbosity=2)
