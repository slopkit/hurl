"""Run by test/e2e-new-apps.sh: asks the VM for the app `fresh` and leaves its
key and its token in the folder it is given."""

import json
import os
import sys
import urllib.error
import urllib.request

from new_apps_test import Pile

pile = Pile(port=18790)
# The VM's name for this machine.
pile.url = "http://10.0.2.2:18790"


def ask(**claims):
    token = pile.token(**{"org": "e2e", "app": "fresh", "repository": "fresh", "hosts": ["fresh.127.0.0.1.nip.io"], **claims})
    request = urllib.request.Request("http://127.0.0.1:18788/v1/apps", data=b"", headers={"Authorization": f"Bearer {token}"})
    try:
        with urllib.request.urlopen(request, timeout=120) as answer:
            return answer.status, json.load(answer)
    except urllib.error.HTTPError as answer:
        return answer.code, json.load(answer)


def expect(status, words, **claims):
    code, answer = ask(**claims)
    if code != status or words not in answer["error"]:
        sys.exit(f"expected {status} with '{words}' for {claims}, got {code}: {answer.get('error')}")
    print(f"ok: {code} {answer['error']}")


code, made = ask()
if code != 200:
    sys.exit(f"no app: {code} {made['error']}")
code, again = ask()
if (code, again["token"], again["created"]) != (200, made["token"], False):
    sys.exit("the same request again gave something else")
print("ok: the same request gives the same token")

expect(409, "belongs to the repository 'fresh'", repository_id="other")
expect(409, "exists already", app="example", hosts=[])
expect(409, "in use on the cluster", app="databases", hosts=[])
expect(409, "reserved", app="garage", hosts=[])
expect(409, "in use by 'example'", app="other", hosts=["example.127.0.0.1.nip.io"])
expect(409, "not below", app="other", hosts=["other.example.com"])
expect(401, "expired", exp=1)
expect(401, "udience", aud="somebody")

for name in ("kubeconfig", "token"):
    with open(os.path.join(sys.argv[1], name), "w") as f:
        f.write(again[name])
