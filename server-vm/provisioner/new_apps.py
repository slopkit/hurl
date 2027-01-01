"""New applications for a server that signs its requests, such as Pile.

`POST /v1/apps` makes the namespace, the deploy key and the provisioning token
of an app that nobody has yet. Who may ask, and for what, is in a token (JWT)
that lives a few minutes and that the server signs with its own key: this
service holds no secret for it. It listens on a port of its own, which serves
nothing else, so that port can be opened to places the rest is closed to.

Claims: `iss` and `aud` as configured, `sub` = pile:new-app, `exp`, `org`,
`repository` and `repository_id`, `app`, and `hosts`, the names it answers at.
A Personal Organisation has `personal` = true and its `org_slug`, too.

Configuration, the JSON file that PUSH_PROVISION_NEW_APPS names:
  host, port      where to listen
  issuer          address of the server. Its keys are at /.well-known/jwks.json
  audience        what `aud` has to be
  organisations   id of each organisation that may ask -> where the images of
                  its repositories are, such as code.example.com/acme
  domains         domains that hosts have to be below
  personal        null, or what the issuer's Personal Organisations may make,
                  each of them: `registry`, where the images are
                  (<registry>/<org_slug>/<repository>), `domains` of their own,
                  and `each` and `most`, how many apps one and all of them have
  state           file with what was made, for root only
"""

import json
import os
import re
import secrets
import sys
import threading
from datetime import datetime, timezone

import jwt

SUBJECT = "pile:new-app"
CLAIMS = ("org", "repository", "repository_id", "app")
LABEL = r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?"
PERSONAL_PREFIX = "p-"
PERSONAL_HOSTS = 3
HOST_RE = re.compile(rf"(?=.{{1,253}}\Z)({LABEL}\.)+{LABEL}")


class Refused(Exception):
    """An answer other than 200, with words for a person."""

    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class NewApps:
    def __init__(self, config, static_apps, run_helper):
        self.config = config
        self.static_apps = static_apps
        self.run_helper = run_helper
        self.lock = threading.Lock()
        # Cloudflare refuses some of Python's own names for itself.
        self.keys = jwt.PyJWKClient(
            config["issuer"] + "/.well-known/jwks.json", headers={"User-Agent": "push-provisioner"}, timeout=10
        )
        self.made = {}
        try:
            with open(config["state"], encoding="utf-8") as handle:
                self.made = json.load(handle)["apps"]
        except FileNotFoundError:
            pass
        self.identities = self.by_token()

    def by_token(self):
        """Without the apps of Personal Organisations, which have no token."""
        return {
            made["token"]: {"app": app, "registry": made["registry"]}
            for app, made in self.made.items()
            if made.get("token")
        }

    def save(self, made):
        """Before anybody hears of a token, it is on the disk."""
        path = self.config["state"]
        with open(os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as handle:
            json.dump({"apps": made}, handle, indent=2)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(path + ".new", path)
        # New dicts: requests in other threads go through the old ones.
        self.made = made
        self.identities = self.by_token()

    def claims(self, token):
        try:
            key = self.keys.get_signing_key_from_jwt(token)
            claims = jwt.decode(
                token,
                key,
                algorithms=["ES256"],
                issuer=self.config["issuer"],
                audience=self.config["audience"],
                leeway=10,
                options={"require": ["exp", "iss", "aud", "sub"]},
            )
        except jwt.PyJWKClientConnectionError as exc:
            raise Refused(503, f"cannot read the keys of {self.config['issuer']}: {exc}") from exc
        except jwt.PyJWTError as exc:
            raise Refused(401, f"invalid token: {exc}") from exc
        if claims["sub"] != SUBJECT:
            raise Refused(403, "this token is not for new apps")
        personal = self.is_personal(claims)
        if not personal and claims.get("org") not in self.config["organisations"]:
            raise Refused(403, "this organisation may not make apps here")
        names = (*CLAIMS, "org_slug") if personal else CLAIMS
        if not all(isinstance(claims.get(name), str) and claims[name] for name in names):
            raise Refused(400, f"the token has to name {', '.join(names)}")
        hosts = claims.get("hosts")
        if not isinstance(hosts, list) or not all(isinstance(h, str) and HOST_RE.fullmatch(h) for h in hosts):
            raise Refused(400, "`hosts` has to be a list of host names in small letters")
        return claims

    def is_personal(self, claims):
        """An organisation that the operator named is never one of these."""
        return (
            bool(self.config.get("personal"))
            and claims.get("personal") is True
            and claims.get("org") not in self.config["organisations"]
        )

    def personal_registry(self, claims):
        """What a stranger may ask for, apart from what everybody may not."""
        rules, app, hosts = self.config["personal"], claims["app"], claims["hosts"]
        if not app.startswith(PERSONAL_PREFIX):
            raise Refused(409, f"The name '{app}' has to begin with '{PERSONAL_PREFIX}'.")
        if not 1 <= len(hosts) <= PERSONAL_HOSTS:
            raise Refused(409, f"An app here has 1 to {PERSONAL_HOSTS} addresses.")
        for host in hosts:
            # The certificate of the server is for one label more than the domain.
            if host.partition(".")[2] not in rules["domains"]:
                raise Refused(409, f"The address '{host}' is not directly below {' or '.join(rules['domains'])}.")
        if app not in self.made:
            personal = [made for made in self.made.values() if made.get("personal")]
            if sum(made["org"] == claims["org"] for made in personal) >= rules["each"]:
                raise Refused(409, f"You have {rules['each']} apps here already, which is as many as one person can have.")
            if len(personal) >= rules["most"]:
                raise Refused(409, "There is no room for another app here. Ask whoever runs this server.")
        return f"{rules['registry']}/{claims['org_slug']}/{claims['repository']}".lower()

    def make(self, token):
        claims = self.claims(token)
        with self.lock:
            return self.make_for(claims)

    def make_for(self, claims):
        app, hosts = claims["app"], claims["hosts"]
        known = self.made.get(app)
        if known and (known["org"], known["repository_id"]) != (claims["org"], claims["repository_id"]):
            raise Refused(409, f"The name '{app}' belongs to the repository '{known['repository']}'.")
        if not known and app in self.static_apps:
            raise Refused(409, f"The name '{app}' belongs to an app that exists already.")
        personal = self.is_personal(claims)
        if personal:
            registry = self.personal_registry(claims)
        else:
            # An image's name has small letters only.
            registry = f"{self.config['organisations'][claims['org']]}/{claims['repository']}".lower()
        domains = self.config["domains"]
        for host in hosts:
            if not personal and not any(host.endswith("." + domain) for domain in domains):
                raise Refused(409, f"The address '{host}' is not below {' or '.join(domains)}.")
            for other, made in self.made.items():
                if other != app and host in made["hosts"]:
                    raise Refused(409, f"The address '{host}' is meant for '{other}'.")

        command = ["new-personal-app", app, claims["repository_id"], registry] if personal else ["new-app", app, claims["repository_id"]]
        code, kubeconfig, stderr = self.run_helper([*command, *hosts])
        if code == 4:
            raise Refused(409, stderr.strip())
        if code == 2:
            raise Refused(400, stderr.strip().removeprefix("ERROR: "))
        if code != 0 or not kubeconfig.strip():
            sys.stderr.write(stderr)
            raise Refused(500, f"could not make '{app}': {stderr.strip() or 'no kubeconfig'}")

        # The token makes previews and puts images on the node: not for strangers.
        token = None if personal else known["token"] if known else secrets.token_hex(32)
        made = {
            "token": token,
            "registry": registry,
            "org": claims["org"],
            "repository": claims["repository"],
            "repository_id": claims["repository_id"],
            "hosts": hosts,
            **({"personal": True} if personal else {}),
            "made_at": known["made_at"] if known else datetime.now(timezone.utc).isoformat(timespec="seconds"),
        }
        self.save({**self.made, app: made})
        sys.stderr.write(f"{'gave the key again of' if known else 'made'} {app} for {claims['repository']}\n")
        answer = {"app": app, "created": not known, "kubeconfig": kubeconfig}
        return {**answer, "token": token} if token else answer


def handler(base, new_apps):
    """The other port's requests, answered with the helpers of `base`."""

    class Handler(base):
        # Whoever is slower than this is not a server that wants an app.
        timeout = 30

        def do_POST(self):
            if not self.drain():
                return
            header = self.headers.get("Authorization", "")
            if self.path != "/v1/apps":
                self.fail(404, "not found")
            elif not header.startswith("Bearer "):
                self.fail(401, "missing bearer token")
            else:
                try:
                    self.send_json(200, new_apps.make(header.removeprefix("Bearer ").strip()))
                except Refused as exc:
                    self.fail(exc.status, str(exc))

        def drain(self):
            """Everything is in the token. A body is read and ignored."""
            length = self.headers.get("Content-Length", "0")
            if not length.isdecimal() or int(length) > 64 * 1024 or "Transfer-Encoding" in self.headers:
                self.close_connection = True
                self.fail(413, "no body is needed")
                return False
            self.rfile.read(int(length))
            return True

    return Handler
