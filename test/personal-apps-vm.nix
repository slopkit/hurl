# What holds back an app of a Personal Organisation, on a real k3s: the unit
# test (new-apps.sh) has a stand-in for the cluster. Run by personal-apps.sh.
# `outside` is the internet, and has the store for backups.
{ push }:
let
  system = "x86_64-linux";
  pkgs = push.inputs.nixpkgs.legacyPackages.${system};

  image =
    name:
    pkgs.dockerTools.buildLayeredImage {
      inherit name;
      tag = "1";
      contents = [
        pkgs.busybox
        pkgs.python3Minimal
        pkgs.sqlite
        (pkgs.runCommand "tries" { } "mkdir $out; cp -r ${./fixtures/personal} $out/tries")
      ];
      config.Cmd = [
        "/bin/sh"
        "-c"
        "mkdir -p /www; echo Hello from $HOSTNAME > /www/index.html; exec httpd -f -p 80 -h /www"
      ];
    };
  shop = "code.example.com/ola/shop/p-shop";
  links = "code.example.com/acme/links";

  manifest =
    app:
    push.lib.${system}.mkAppPackage {
      deployNix = {
        app = {
          type = "dockerfile";
          storage = {
            enable = true;
            class = "local-path";
          };
        }
        // app;
      };
    };
  shopManifest = manifest {
    name = "p-shop";
    personal = true;
    domain = "shop.example.app";
    build.image = "${shop}:1";
  };
  linksManifest = manifest {
    name = "links";
    domain = "links.example.com";
    build.image = "${links}:1";
  };
in
pkgs.testers.runNixOSTest {
  name = "push-personal-apps";

  nodes.outside = {
    networking.interfaces.eth1.ipv4.addresses = [
      {
        address = "203.0.113.1";
        prefixLength = 24;
      }
      {
        address = "203.0.113.7";
        prefixLength = 24;
      }
    ];
    networking.firewall.allowedTCPPorts = [
      80
      3900
    ];
    environment.systemPackages = [
      pkgs.restic
      pkgs.rclone
      pkgs.python3
    ];
    services.garage = {
      enable = true;
      package = pkgs.garage_2;
      settings = {
        replication_factor = 1;
        rpc_bind_addr = "127.0.0.1:3901";
        rpc_public_addr = "127.0.0.1:3901";
        rpc_secret = "0000000000000000000000000000000000000000000000000000000000000001";
        s3_api = {
          s3_region = "garage";
          api_bind_addr = "0.0.0.0:3900";
        };
      };
    };
    services.nginx = {
      enable = true;
      virtualHosts.default.default = true;
    };
  };

  nodes.cluster =
    { config, pkgs, ... }:
    {
      imports = [ ../server-vm/provisioner.nix ];
      virtualisation = {
        cores = 4;
        memorySize = 4096;
        diskSize = 8192;
        # As on agentix: k3s is in a directory of one btrfs with much else.
        emptyDiskImages = [ 12288 ];
        fileSystems."/home" = {
          device = "/dev/vdb";
          fsType = "btrfs";
          autoFormat = true;
        };
      };
      systemd.tmpfiles.rules = [
        "d /home/k3s/agent/images 0755 root root -"
      ]
      ++ map (i: "L+ /home/k3s/agent/images/${i.name} - - - - ${i}") [
        config.services.k3s.package.airgap-images
        (image shop)
        (image links)
      ];
      networking = {
        interfaces.eth1.ipv4.addresses = [
          {
            address = "203.0.113.2";
            prefixLength = 24;
          }
        ];
        firewall.trustedInterfaces = [ "cni0" ];
      };
      environment.systemPackages = [
        pkgs.kubectl
        pkgs.jq
        pkgs.nftables
        pkgs.restic
        pkgs.btrfs-progs
        pkgs.sqlite
      ];
      environment.sessionVariables.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
      services.k3s = {
        enable = true;
        package = pkgs.k3s_1_36;
        extraFlags = [
          "--node-ip=203.0.113.2"
          "--flannel-iface=eth1"
          "--data-dir=/home/k3s"
        ];
      };
      # Something on the node that only the node may ask, as the provisioner is.
      systemd.services.door = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.busybox}/bin/httpd -f -p 7999 -h /etc";
      };
      push.provision = {
        enable = true;
        apiServer = "https://203.0.113.2:6443";
        tokens = { };
        newApps.personal = {
          enable = true;
          registry = "code.example.com";
          domains = [ "example.app" ];
          closed = [ "203.0.113.7/32" ];
          k3sDataDir = "/home/k3s";
          backup = {
            to = "s3:http://203.0.113.1:3900/personal/apps";
            region = "garage";
            keyFile = "/run/keys/store-key";
            secretFile = "/run/keys/store-secret";
            passwordFile = "/run/keys/store-password";
            onCalendar = "2099-01-01";
            megabytes = 40;
            files = 2000;
            minutes = 4;
          };
        };
      };
    };

  testScript = ''
    import json

    start_all()
    outside.wait_for_open_port(80)
    cluster.wait_for_unit("k3s")
    cluster.wait_for_unit("door")
    cluster.wait_until_succeeds("kubectl -n kube-system rollout status deployment/traefik --timeout=5s", timeout=600)
    cluster.wait_until_succeeds("kubectl -n kube-system rollout status deployment/coredns --timeout=5s", timeout=300)

    # Where backups go: a bucket, and a key that reaches nothing else.
    outside.wait_for_unit("garage")
    outside.wait_until_succeeds("garage status")
    node = outside.succeed("garage node id -q").split("@")[0]
    outside.succeed(f"garage layout assign -z a -c 20G {node}", "garage layout apply --version 1", "garage bucket create personal")
    said = outside.succeed("garage key create backups", "garage bucket allow --read --write personal --key backups")
    keys = {k: next(line.split()[-1] for line in said.splitlines() if line.startswith(k)) for k in ("Key ID", "Secret key")}
    keys = {"key": keys["Key ID"], "secret": keys["Secret key"], "password": "a-main-password-of-the-test-0123456789"}
    outside.succeed(f"cat > /root/store.json <<'END'\n{json.dumps(keys)}\nEND")
    for name, value in keys.items():
        cluster.succeed(f"mkdir -p -m 700 /run/keys; umask 077; echo {value} > /run/keys/store-{name}")

    # Garage's namespace is part of Push's server.
    cluster.succeed("kubectl create namespace garage")
    cluster.succeed("push-provisioner new-app links 1 links.example.com > links.kubeconfig")
    cluster.succeed("push-provisioner new-personal-app p-shop 2 code.example.com/ola/shop shop.example.app > shop.kubeconfig")
    links, shop = ("kubectl --kubeconfig links.kubeconfig -n links ", "kubectl --kubeconfig shop.kubeconfig -n p-shop ")

    with subtest("both apps come up with what Push makes of deploy.nix, and answer at their address"):
        # cert-manager is not here, and its annotation does nothing.
        cluster.succeed(links + "apply -f ${linksManifest}", shop + "apply -f ${shopManifest}")
        for kubectl, app, host in ((links, "links", "links.example.com"), (shop, "p-shop", "shop.example.app")):
            cluster.wait_until_succeeds(kubectl + f"rollout status deployment/{app} --timeout=5s", timeout=300)
            cluster.wait_until_succeeds(f"curl -fsS -H 'Host: {host}' http://203.0.113.2/ | grep 'Hello from {app}'", timeout=60)

    def address(kind, space, name=""):
        field = "{.items[0].status.podIP}" if kind == "pods" else "{.spec.clusterIP}"
        return cluster.succeed(f"kubectl -n {space} get {kind} {name} -o jsonpath='{field}'").strip()

    def reach(app, where):
        """What a pod of the app gets from there."""
        return run(app, f"wget -T 4 -q -O /dev/null {where}")

    def run(app, what):
        return f"{shop if app == 'p-shop' else links} exec deploy/{app} -- {what}"

    def closed(what):
        """The app runs this, and it does not work. Without a pod to run it in there is no answer at all."""
        what = f"wget -T 4 -q -O /dev/null {what}" if what.startswith("http") else what
        said = cluster.succeed(run("p-shop", f"sh -c '{what} >/dev/null 2>&1 && echo open || echo shut'"))
        assert "shut" in said, f"open: {what}"

    with subtest("a personal app reaches the internet and itself"):
        cluster.wait_until_succeeds(reach("p-shop", "http://203.0.113.1/"), timeout=60)
        cluster.succeed(reach("p-shop", "http://p-shop.p-shop.svc.cluster.local/"))

    with subtest("and nothing of the others, where an ordinary app does"):
        api = address("services", "default", "kubernetes")
        for what, where in {
            "another app's pod": "http://" + address("pods", "links"),
            "another app's Service": "http://links.links.svc.cluster.local/",
            "a service of the cluster": "http://traefik.kube-system.svc.cluster.local/",
            "the node": "http://203.0.113.2:7999/hostname",
            "the node from inside": "http://10.42.0.1:7999/hostname",
            "a closed address": "http://203.0.113.7/",
        }.items():
            status, _ = cluster.execute(reach("links", where))
            # Traefik answers 404, which is an answer.
            assert status == 0 or "traefik" in where, f"the test reaches nothing at {what}"
            closed(where)
            print(f"closed: {what}")
        for target in (f"{api} 443", "203.0.113.2 6443"):
            cluster.succeed(f"{links} exec deploy/links -- nc -z -w 4 {target}")
            closed(f"nc -z -w 4 {target}")
        # And nobody reaches it but Traefik.
        cluster.fail(reach("links", "http://" + address("pods", "p-shop")))

    target = address("pods", "links")
    gate = cluster.succeed("ip -6 addr show cni0 | grep -o 'fe80[0-9a-f:]*' | head -1").strip()
    six = cluster.succeed(links + "exec deploy/links -- ip -6 addr show eth0 | grep -o 'fe80[0-9a-f:]*'").strip()

    with subtest("nor over IPv6, which has no network policies"):
        for where in (f"{gate} 7999", f"{gate} 6443"):
            cluster.succeed(run("links", f"python3 /tries/link.py {where}"))
            closed(f"python3 /tries/link.py {where}")
        closed(f"python3 /tries/link.py {six} 80")

    with subtest("nor from an address that it made up"):
        cluster.succeed(run("links", f"python3 /tries/raw.py {address('pods', 'kube-system', '-l k8s-app=kube-dns')} 8080 10.42.0.250"))
        closed(f"python3 /tries/raw.py {target} 80 10.42.0.250")
        said = cluster.execute(run("p-shop", f"python3 /tries/raw.py {target} 80 10.42.0.250") + " 2>&1")[1]
        assert "Operation not permitted" in said, said

    with subtest("root in its containers is nobody on the node, and its volume works"):
        users = cluster.succeed(shop + "exec deploy/p-shop -- cat /proc/self/uid_map").split()
        assert users[:2] == ["0", users[1]] and int(users[1]) >= 65536, users
        cluster.succeed(shop + "exec deploy/p-shop -- sh -c 'echo kept > /data/file'")
        cluster.succeed(shop + "rollout restart deployment/p-shop", shop + "rollout status deployment/p-shop --timeout=120s")
        assert "kept" in cluster.succeed(shop + "exec deploy/p-shop -- cat /data/file")

    image = "${shop}:1"
    rights = {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["NET_RAW"]}}
    spec = {"hostUsers": False, "runtimeClassName": "push-personal", "securityContext": {"seccompProfile": {"type": "RuntimeDefault"}}}
    container = {"name": "a", "image": image, "securityContext": rights}

    def pod(c={}, **more):
        return {"apiVersion": "v1", "kind": "Pod", "spec": {**spec, "containers": [{**container, **c}], **more}}

    def ingress(annotations={}, path="/", host="shop.example.app", **spec):
        backend = {"service": {"name": "p-shop", "port": {"number": 80}}}
        rule = {"http": {"paths": [{"path": path, "pathType": "ImplementationSpecific", "backend": backend}]}}
        rule = {**rule, "host": host} if host else rule
        return {"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": {"annotations": annotations}, "spec": {"rules": [rule], **spec}}

    def service(**spec):
        return {"apiVersion": "v1", "kind": "Service", "spec": {"selector": {"app": "p-shop"}, "ports": [{"port": 80}], **spec}}

    def volume(**spec):
        size = {"requests": {"storage": "1Gi"}}
        return {"apiVersion": "v1", "kind": "PersistentVolumeClaim", "spec": {"accessModes": ["ReadWriteOnce"], "resources": size, **spec}}

    def create(kubectl, space, thing):
        thing = {**thing, "metadata": {**thing.get("metadata", {}), "name": "try", "namespace": space}}
        cluster.succeed(f"cat > try.json <<'END'\n{json.dumps(thing)}\nEND")
        return cluster.execute(kubectl + "create --dry-run=server -f try.json 2>&1")

    def write(name, thing):
        cluster.succeed(f"cat > {name}.json <<'END'\n{json.dumps(thing)}\nEND")

    def start(name, command, space="p-shop", **more):
        """A pod that runs this, and nothing else."""
        thing = pod({"command": command, "imagePullPolicy": "Never"}, restartPolicy="Never", **more)
        if space == "links":
            thing["spec"] = {"restartPolicy": "Never", "containers": [{"name": "a", "image": "${links}:1", "imagePullPolicy": "Never", "command": command}]}
        write(name, {**thing, "metadata": {"name": name, "namespace": space}})
        cluster.succeed(f"kubectl create -f {name}.json")

    def ended(name, space="p-shop"):
        cluster.wait_until_succeeds(f"kubectl -n {space} get pod {name} -o jsonpath='{{.status.phase}}' | grep Succeeded", timeout=120)
        return cluster.succeed(f"kubectl -n {space} logs {name}")

    def no_policy():
        """Takes the policy away, as it is when nobody has written its rules yet. What is left is the node."""
        cluster.succeed("kubectl -n p-shop delete networkpolicy push-personal; kubectl -n p-two delete networkpolicy push-personal")
        cluster.wait_until_fails("iptables -S | grep -F push-personal", timeout=60)
        two = "http://" + address("pods", "p-two") + "/first.py"
        cluster.wait_until_succeeds(reach("links", two), timeout=60)
        for where in (two, f"http://{target}/", "http://203.0.113.2:7999/hostname", "http://10.42.0.1:7999/hostname", "http://203.0.113.7/"):
            closed(where)
            print(f"closed without a policy: {where}")
        cluster.succeed(reach("p-shop", "http://203.0.113.1/"), reach("p-shop", "http://p-shop.p-shop.svc.cluster.local/"))
        cluster.succeed("curl -fsS -H 'Host: shop.example.app' http://203.0.113.2/ | grep 'Hello from p-shop'")
        cluster.succeed("push-provisioner new-personal-app p-shop 2 code.example.com/ola/shop shop.example.app > shop.kubeconfig")
        cluster.succeed("push-provisioner new-personal-app p-two 3 code.example.com/ola/shop two.example.app > two.kubeconfig")
        cluster.wait_until_succeeds(reach("p-shop", "http://203.0.113.1/"), timeout=60)

    # Somebody else's, who is no better protected than p-shop is.
    cluster.succeed("push-provisioner new-personal-app p-two 3 code.example.com/ola/shop two.example.app > two.kubeconfig")
    start("two", ["httpd", "-f", "-p", "80", "-h", "/tries"], space="p-two")

    # Who got through writes a line here.
    cluster.succeed(run("links", "sh -c 'nc -lk -p 9000 -e sh -c \"echo got >> /data/got\" >/dev/null 2>&1 &'"))

    with subtest("it has no network before its policy counts"):
        start("early", ["python3", "/tries/first.py", target, "9000"], space="links")
        assert "connected after" in ended("early", "links"), "an ordinary pod is as fast as ever"
        cluster.succeed(run("links", "rm /data/got"))
        for i in range(4):
            start(f"early{i}", ["python3", "/tries/first.py", target, "9000"])
            said = ended(f"early{i}")
            assert "never connected" in said, said
        # And what it wants is there, a moment later.
        start("outside", ["python3", "/tries/first.py", "203.0.113.1", "80"])
        assert "connected after" in ended("outside")
        no_policy()
        cluster.fail(run("links", "cat /data/got"))

    with subtest("nor after somebody took its pod away and its processes go on"):
        loop = f"trap \"\" TERM; : stays-{target}; while :; do nc -w 1 {target} 9000 </dev/null; sleep 0.2; done"
        start("stays", ["sh", "-c", loop], terminationGracePeriodSeconds=600)
        cluster.wait_until_succeeds("kubectl -n p-shop get pod stays -o jsonpath='{.status.phase}' | grep Running", timeout=60)
        cluster.succeed(shop + "delete pod stays --force --grace-period=0 --wait=false")
        seen = 0
        for _ in range(20):
            seen += cluster.execute(f"pgrep -f 'stay[s]-{target}'")[0] == 0
            cluster.execute("sleep 0.5")
        print(f"it went on for {seen} of 20 looks")
        cluster.fail(run("links", "cat /data/got"))

    with subtest("the node forgets nobody, and knows only them"):
        mine = cluster.succeed("ip -json link show | jq -r '.[].ifname' | grep veth").split()
        for how in ("reload push-personal", "restart push-personal", "restart k3s"):
            cluster.succeed(f"systemctl {how}")
            cluster.wait_for_unit("push-personal")
            cluster.wait_until_succeeds(run("p-shop", "true"), timeout=120)
            known = cluster.succeed("nft list set bridge push_personal pods")
            known = [i for i in mine if i in known]
            assert len(known) == 2 and len(mine) > 5, (known, mine)
            closed(f"http://{target}/")
            cluster.succeed(reach("links", "http://203.0.113.2:7999/hostname"))

    with subtest("what its key can make"):
        for thing in (pod(), pod({"securityContext": {**rights, "capabilities": {"drop": ["ALL"], "add": ["CHOWN"]}}}), ingress(), service(), volume(), pod(volumes=[{"name": "a", "emptyDir": {}}])):
            status, said = create(shop, "p-shop", thing)
            assert status == 0, said

    with subtest("what its key cannot make"):
        alone = {"topologyKey": "kubernetes.io/hostname", "labelSelector": {}, "namespaceSelector": {}}
        for why, words, thing in (
            ("an image of somebody else", "images have to be", pod({"image": "${links}:1"})),
            ("an image whose name only begins the same", "images have to be", pod({"image": "code.example.com/ola/shopping:1"})),
            ("somebody else's image at the start", "images have to be", pod(initContainers=[{**container, "name": "b", "image": "docker.io/library/nginx"}])),
            ("root of the node", "hostUsers", pod(hostUsers=True)),
            ("root of the node, unsaid", "hostUsers", pod(hostUsers=None)),
            ("more rights", "allowPrivilegeEscalation", pod({"securityContext": {}})),
            ("raw sockets", "NET_RAW", pod({"securityContext": {"allowPrivilegeEscalation": False}})),
            ("raw sockets, by dropping something else", "NET_RAW", pod({"securityContext": {**rights, "capabilities": {"drop": ["CHOWN"]}}})),
            ("raw sockets at the start", "NET_RAW", pod(initContainers=[{**container, "name": "b", "securityContext": {"allowPrivilegeEscalation": False}}])),
            ("raw sockets after all", "NET_RAW", pod({"securityContext": {**rights, "capabilities": {"drop": ["ALL"], "add": ["NET_RAW"]}}})),
            ("a pod that the node does not know", "runtimeClassName", pod(runtimeClassName=None)),
            ("no seccomp", "seccomp", pod(securityContext={})),
            ("a privileged container", "privileged", pod({"securityContext": {"privileged": True}})),
            ("the node's network", "hostNetwork", pod(hostNetwork=True)),
            ("the node's files", "hostPath", pod(volumes=[{"name": "a", "hostPath": {"path": "/"}}])),
            ("a file server", "volumes are", pod(volumes=[{"name": "a", "nfs": {"server": "10.0.0.1", "path": "/"}}])),
            ("a question asked by the node", "127.0.0.1", pod({"livenessProbe": {"httpGet": {"host": "127.0.0.1", "port": 7999}}})),
            ("a place before all others", "priorityClassName", pod(priorityClassName="system-node-critical")),
            ("a node without anybody else", "no affinity", pod(nodeName="cluster", affinity={"podAntiAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": [alone]}})),
            ("more memory than there is for it", "exceeded quota", pod({"resources": {"limits": {"memory": "3Gi"}}})),
            ("the address of somebody else", "answers at", ingress(host="links.example.com")),
            ("every address", "answers at", ingress(host=None)),
            ("whatever nobody has", "defaultBackend", ingress(defaultBackend={"service": {"name": "p-shop", "port": {"number": 80}}})),
            ("a certificate", "no tls", ingress(tls=[{"hosts": ["links.example.com"], "secretName": "a"}])),
            ("a certificate by annotation", "no annotations", ingress({"cert-manager.io/cluster-issuer": "default"})),
            ("a Middleware of somebody else", "no annotations", ingress({"traefik.ingress.kubernetes.io/router.middlewares": "a-b@kubernetescrd"})),
            ("a rule in a path", "paths are plain", ingress(path="/`) || Host(`links.example.com")),
            ("a name that leads elsewhere", "type ClusterIP", service(type="ExternalName", externalName="links.links.svc.cluster.local")),
            ("a port of the node", "type ClusterIP", service(type="NodePort")),
            ("a load balancer", "type ClusterIP", service(type="LoadBalancer")),
            ("an address of somebody else", "externalIPs", service(externalIPs=["203.0.113.1"])),
            ("a Service for any address", "need a selector", service(selector=None)),
            ("a volume of somebody else", "volumes are new ones", volume(volumeName="pvc-1")),
            ("a volume by its label", "volumes are new ones", volume(selector={"matchLabels": {"a": "b"}})),
            ("more room than there is for it", "exceeded quota", volume(resources={"requests": {"storage": "20Gi"}})),
            ("a Middleware", "cannot create", {"apiVersion": "traefik.io/v1alpha1", "kind": "Middleware", "spec": {"stripPrefix": {}}}),
            ("another network policy", "cannot create", {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "spec": {"podSelector": {}}}),
            ("a Role", "cannot create", {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "rules": []}),
        ):
            status, said = create(shop, "p-shop", thing)
            assert status != 0 and words in said, f"{why}: {said}"
            print(f"refused: {why}")
        for what in ("delete networkpolicies", "delete resourcequotas", "patch namespaces", "get secrets -n links", "get services -n garage", "patch pods --subresource=ephemeralcontainers"):
            assert "no" in cluster.execute(shop + f"auth can-i {what}")[1], what
        # Nor does it choose the volume later.
        write("late", {**volume(storageClassName="local-path"), "metadata": {"name": "late"}})
        cluster.succeed(shop + "create -f late.json")
        said = cluster.fail(shop + """patch pvc late --type=merge -p '{"spec":{"volumeName":"theirs"}}' 2>&1""")
        assert "nobody chooses the volumeName" in said, said
        cluster.succeed(shop + "label pvc late a=b")
        # Nor does the cluster choose an old one for it that nobody uses.
        old = {"storageClassName": "old", "accessModes": ["ReadWriteOnce"]}
        write("theirs", {"apiVersion": "v1", "kind": "PersistentVolume", "metadata": {"name": "theirs"}, "spec": {**old, "capacity": {"storage": "1Gi"}, "hostPath": {"path": "/home/theirs"}}})
        write("old", {**volume(**old), "metadata": {"name": "old"}})
        cluster.succeed("kubectl create -f theirs.json", shop + "create -f old.json")
        cluster.wait_until_succeeds("kubectl get pv theirs -o jsonpath='{.spec.claimRef.name}' | grep old", timeout=60)
        cluster.succeed("sleep 5")
        assert cluster.succeed(shop + "get pvc old -o jsonpath='{.status.phase} {.spec.volumeName}'").strip() == "Pending"
        cluster.succeed(shop + "delete pvc old", "kubectl delete pv theirs")
        for what in ("provision-app", "ensure-app", "ensure-app --adopt"):
            assert "somebody's own" in cluster.fail(f"push-provisioner {what} p-shop 2>&1")
        # With such a name Traefik would take its Service `shop` for the one of p-shop.
        assert "too close" in cluster.fail("push-provisioner new-personal-app p-shop-p 4 code.example.com/eve/shop eve.example.app 2>&1")

    with subtest("nor does it change what is there into that"):
        things = {kind: cluster.succeed(shop + f"get {kind} -o name").split()[0] for kind in ("deployments", "replicasets", "pods", "services", "ingresses")}
        image = json.dumps([{"op": "replace", "path": "/spec/template/spec/containers/0/image", "value": "${links}:1"}])
        elsewhere = json.dumps([{"op": "replace", "path": "/spec/rules/0/host", "value": "links.example.com"}])
        for kind, words, how in (
            ("deployments", "images have to be", f"--type=json -p '{image}'"),
            ("replicasets", "images have to be", f"--type=json -p '{image}'"),
            ("pods", "images have to be", "--type=json -p '" + image.replace("/template/spec", "") + "'"),
            ("services", "type ClusterIP", """-p '{"spec": {"type": "ExternalName", "externalName": "links.links.svc.cluster.local"}}'"""),
            ("services", "externalIPs", """-p '{"spec": {"externalIPs": ["203.0.113.1"]}}'"""),
            ("services", "need a selector", """--type=merge -p '{"spec": {"selector": null}}'"""),
            ("ingresses", "answers at", f"--type=json -p '{elsewhere}'"),
            ("ingresses", "no annotations", """-p '{"metadata": {"annotations": {"cert-manager.io/cluster-issuer": "default"}}}'"""),
        ):
            said = cluster.fail(shop + f"patch {things[kind]} {how} 2>&1")
            assert words in said, f"{kind}: {said}"

    with subtest("other namespaces are as free as before"):
        for thing in (pod({"image": "docker.io/library/nginx"}, hostUsers=None, securityContext={}), ingress(host="else.example.com"), service(type="ExternalName", externalName="a.example.com")):
            status, said = create(links, "links", thing)
            assert status == 0, said

    store = json.loads(outside.succeed("cat /root/store.json"))

    def backup():
        """A night. Gives what whoever watches the cluster reads about each app."""
        status, _ = cluster.execute("systemctl start push-personal-backup", timeout=900)
        said = json.loads(cluster.succeed("kubectl -n kube-system get configmap push-personal-backups -o json"))["data"]
        said = {key: json.loads(value) for key, value in said.items()}
        print(json.dumps(said, indent=1))
        cluster.succeed("! test -e /home/k3s/push-personal-backup/now")
        assert (status == 0) == (not any(e["problem"] for e in said.values())), "the unit says what the reports say"
        return said

    def uid(space):
        return cluster.succeed(f"kubectl get namespace {space} -o jsonpath='{{.metadata.uid}}'").strip()

    def disk(space, claim):
        name = cluster.succeed(f"kubectl -n {space} get pvc {claim} -o jsonpath='{{.spec.volumeName}}'")
        return cluster.succeed(f"kubectl get pv {name} -o jsonpath='{{.spec.hostPath.path}}{{.spec.local.path}}'").strip()

    def same(folder):
        """One line for all names, contents, owners, rights and times in it."""
        tar = f"tar --sort=name --numeric-owner --warning=no-file-ignored -C {folder} -c ."
        return cluster.succeed(f"{tar} | sha256sum; {tar} | tar --full-time -tv").splitlines()

    def restic(id, password):
        return (
            f"AWS_ACCESS_KEY_ID={store['key']} AWS_SECRET_ACCESS_KEY={store['secret']} AWS_DEFAULT_REGION=garage RESTIC_PASSWORD={password}"
            f" restic --no-cache -o s3.bucket-lookup=path -r s3:http://203.0.113.1:3900/personal/apps/{id} "
        )

    def password(id):
        """The line in docs/guide.md, on another machine."""
        line = "import hmac, sys; print(hmac.digest(sys.stdin.read().strip().encode(), sys.argv[1].encode(), 'sha256').hex())"
        return outside.succeed(f'echo {store["password"]} | python3 -c "{line}" {id}').strip()

    def two(name, command):
        """A pod of the other app, with the app's volume."""
        write("claim", {**volume(storageClassName="local-path"), "metadata": {"name": "data", "namespace": "p-two"}})
        cluster.succeed("kubectl apply -f claim.json")
        mounts = [{"name": "data", "mountPath": "/data"}]
        thing = pod({"command": command, "imagePullPolicy": "Never", "volumeMounts": mounts}, volumes=[{"name": "data", "persistentVolumeClaim": {"claimName": "data"}}])
        write(name, {**thing, "metadata": {"name": name, "namespace": "p-two"}})
        cluster.succeed(f"kubectl create -f {name}.json")
        cluster.wait_until_succeeds(f"kubectl -n p-two get pod {name} -o jsonpath='{{.status.phase}}' | grep Running", timeout=120)

    with subtest("backups of two apps, one of which does all to break them"):
        two("keeper", ["sh", "-c", "echo theirs > /data/file; exec sleep 100000"])
        claim = cluster.succeed("kubectl -n p-shop get pvc -o json | jq -r '.items[] | select(.spec.volumeName) | .metadata.name'").strip()
        shop_disk = disk("p-shop", claim)
        two_disk = disk("p-two", "data")
        assert shop_disk.startswith("/home/k3s/storage/"), shop_disk
        cluster.succeed(run("p-shop", "sh -c 'echo kept > /data/file; sh /tries/writes.sh >/dev/null 2>&1 </dev/null &'"))
        did = cluster.succeed("kubectl -n p-two exec keeper -- python3 /tries/hostile.py")
        assert "no snapshot" in did, did
        print(did)
        # What no pod can make, in case one finds a way.
        cluster.succeed(f"mkdir {two_disk}/devices; cd {two_disk}/devices; mknod disk b 253 16; mknod memory c 1 1")
        said = backup()
        ids = {"p-shop": f"p-shop.{uid('p-shop')}", "p-two": f"p-two.{uid('p-two')}"}
        assert set(said) == {"all", *ids.values()}, said
        assert said[ids["p-shop"]]["saved"] and not said[ids["p-shop"]]["problem"]
        if "a subvolume" not in did:
            cluster.succeed(f"btrfs subvolume create {two_disk}/inner")
        said = backup()
        assert "subvolume" in said[ids["p-two"]]["problem"], said
        cluster.succeed(f"btrfs subvolume delete {two_disk}/inner")
        assert not any(e["problem"] for e in backup().values())

    with subtest("an app that is too large, or has too many files, is reported, and the others get theirs"):
        first = said[ids["p-shop"]]["saved"]
        for make, words in (
            ("truncate -s 4096G /data/huge", "more than 40 MB"),
            ("mkdir /data/many; cd /data/many; seq 3000 | xargs touch", "more than 2000 files"),
            ("i=0; while [ $i -lt 40 ]; do d=$(printf %0120d 0); mkdir $d; cd $d; i=$((i+1)); done", "cannot be read"),
        ):
            cluster.succeed(f"kubectl -n p-two exec keeper -- sh -c 'mkdir -p /data/much; cd /data/much; {make}'")
            # It is the first in line, so the other one comes after the failure.
            said = backup()
            assert words in said[ids["p-two"]]["problem"], said
            turns = cluster.succeed("journalctl -u push-personal-backup -o cat | grep -E '^p-(two|shop): ' | tail -2").splitlines()
            assert turns[0].startswith("p-two") and turns[1].startswith("p-shop: saved"), turns
            assert said[ids["p-shop"]]["saved"] > first
            first = said[ids["p-shop"]]["saved"]
            cluster.succeed(f"rm -rf {two_disk}/huge {two_disk}/many {two_disk}/much")
        assert not any(e["problem"] for e in backup().values())

    with subtest("no pod and no deploy key finds a key of the store, and no app opens the backups of another"):
        secrets = [store["key"], store["secret"], store["password"], *(password(id) for id in ids.values())]
        everything = cluster.succeed("kubectl get secrets,configmaps,pods,jobs --all-namespaces -o json")
        pods = "".join(cluster.succeed(what) for what in (
            run("p-shop", "sh -c 'env; cat /proc/mounts /proc/*/environ /proc/*/cmdline'"),
            "kubectl -n p-two exec keeper -- sh -c 'env; cat /proc/mounts /proc/*/environ /proc/*/cmdline'",
        ))
        for secret in secrets:
            assert len(secret) > 20 and secret not in everything and secret not in pods
            cluster.fail(f"grep -rqF {secret} /home/k3s/storage /home/k3s/push-personal-backup /var/lib/push-personal-backup /etc/push-provision /var/lib/push-provision")
            cluster.fail(f"journalctl -u push-personal-backup | grep -F {secret}")
        for space in ("kube-system", "p-two"):
            for what in ("get configmaps", "get secrets", "list pods", "create pods --subresource=exec"):
                assert "no" in cluster.execute(f"kubectl --kubeconfig shop.kubeconfig auth can-i {what} -n {space}")[1], what
        rights = cluster.succeed("stat -c '%a %U' /home/k3s/push-personal-backup /var/lib/push-personal-backup /home/k3s/storage")
        assert rights.splitlines()[:2] == ["700 root", "700 root"], rights
        outside.succeed(restic(ids["p-shop"], password(ids["p-shop"])) + "snapshots")
        for mine, theirs in ((ids["p-shop"], ids["p-two"]), (ids["p-two"], ids["p-shop"])):
            assert "wrong password" in outside.fail(restic(theirs, password(mine)) + "snapshots 2>&1")

    with subtest("both come back from it"):
        before = same(f"{two_disk}/hostile")
        cluster.succeed(run("p-shop", "sh -c 'rm -rf /data/*'"))
        cluster.succeed("kubectl -n p-two exec keeper -- sh -c 'rm -rf /data/hostile; echo spoilt > /data/file'")
        assert "Stop it first" in cluster.fail("push-personal-backup restore p-shop 2>&1")
        cluster.succeed("kubectl -n p-shop scale deployment --all --replicas=0", "kubectl -n p-two delete pod keeper two --grace-period=1")
        cluster.wait_until_fails("kubectl -n p-shop get pods --field-selector=status.phase!=Succeeded,status.phase!=Failed -o name | grep .", timeout=90)
        print(cluster.succeed("push-personal-backup restore p-shop"))
        print(cluster.succeed("push-personal-backup restore p-two"))
        after = same(f"{two_disk}/hostile")
        assert after == before, set(after) ^ set(before)
        assert cluster.succeed(f"cat {two_disk}/file") == "theirs\n"
        cluster.succeed("test -z \"$(find /home/k3s/storage/*/ -xdev -path '*/before-*' -prune -o \\( -type b -o -type c \\) -print)\"")
        assert cluster.succeed(f"cat {shop_disk}/file") == "kept\n"
        assert cluster.succeed(f"stat -c %a {shop_disk}") == cluster.succeed(f"stat -c %a /home/k3s/storage/before-*.$(basename {shop_disk})")
        # Two rows in each transaction, and the last one may be lost, but not half of one.
        cluster.succeed(f"cp -r {shop_disk} /root/looked-at")
        assert cluster.succeed("sqlite3 /root/looked-at/app.db 'pragma integrity_check'").strip() == "ok"
        rows, total = cluster.succeed("sqlite3 /root/looked-at/app.db 'select count(*), sum(a) from t'").strip().split("|")
        print(f"{rows} rows")
        assert int(rows) > 10 and int(total) == 0
        cluster.succeed("kubectl -n p-shop scale deployment --all --replicas=1", shop + "rollout status deployment/p-shop --timeout=120s")
        assert "kept" in cluster.succeed(shop + "exec deploy/p-shop -- cat /data/file")
        two("keeper", ["sleep", "100000"])
        assert "theirs" in cluster.succeed("kubectl -n p-two exec keeper -- cat /data/file")
        # And without this machine: what docs/guide.md says for that, word by word.
        guide = open("${../docs/guide.md}").read().split("**There is no node:**")[1].split("```console")[1].split("```")[0]
        for said, here in {
            "ID=…": f"ID={store['key']}", "KEY=…": f"KEY={store['secret']}", "REGION=…": "REGION=garage",
            "https://s3.example.com": "http://203.0.113.1:3900", "personal-apps": "personal/apps", "p-shop.0b5c…": ids["p-two"],
        }.items():
            assert said in guide, said
            guide = guide.replace(said, here)
        guide = "set -e\n" + "\n".join(line.removeprefix("$ ") for line in guide.splitlines())
        outside.succeed(f"mkdir /root/away; echo {store['password']} > /root/away/main-password; cat > /root/away/guide.sh <<'END'\n{guide}\nEND")
        said = outside.succeed("cd /root/away && bash guide.sh 2>&1")
        print(said)
        assert all(id + "/" in said for id in ids.values()) and "claim:data=" in said, said
        outside.succeed("grep theirs /root/away/back/*/file")

    with subtest("it does not take more of the store than its share"):
        for day in range(12, 20):
            outside.succeed(f"rm -rf /root/big; mkdir /root/big; head -c 35000000 /dev/urandom > /root/big/{day}")
            outside.succeed(restic(ids["p-two"], password(ids["p-two"])) + f"backup --host p-two --time '2026-12-{day} 10:00:00' /root/big")
        said = backup()
        assert "only the last 3 backups" in said[ids["p-two"]]["note"] and not said[ids["p-two"]]["problem"], said
        size = int(outside.succeed(restic(ids["p-two"], password(ids["p-two"])) + "stats --mode raw-data --json latest | grep -o 'total_size\":[0-9]*' | cut -d: -f2"))
        assert size < 120_000_000, size
        assert "3 snapshots" in cluster.succeed(f"push-personal-backup list {ids['p-two']}")
        assert not said[ids["p-shop"]]["note"]

    with subtest("when the store is away, that is reported, and it ends soon"):
        outside.succeed("systemctl stop garage")
        assert "does not answer" in backup()["all"]["problem"]
        outside.succeed("systemctl start garage")
        outside.wait_for_open_port(3900)
        assert not any(e["problem"] for e in backup().values())

    with subtest("when it is killed halfway, nothing stays behind, and the next night goes on"):
        cluster.succeed("btrfs subvolume snapshot -r /home /home/k3s/push-personal-backup/now")
        cluster.succeed("systemctl start --no-block push-personal-backup; sleep 4; systemctl kill -s KILL --kill-whom=main push-personal-backup")
        cluster.wait_until_succeeds("systemctl is-failed push-personal-backup", timeout=60)
        cluster.succeed("! test -e /home/k3s/push-personal-backup/now")
        assert not any(e["problem"] for e in backup().values())
        # The machine went off while old backups were removed: that lock keeps everybody out.
        held = restic(ids["p-shop"], password(ids["p-shop"]))
        cluster.execute(f"{held} --limit-download 5 check --read-data >/dev/null 2>&1 & sleep 8; pkill -KILL restic")
        assert "locked" in cluster.fail(f"{held} cat config 2>&1")
        assert not any(e["problem"] for e in backup().values())
        # What is left of a snapshot goes at the next boot, and not while somebody else uses it.
        cluster.succeed("btrfs subvolume snapshot -r /home /home/k3s/push-personal-backup/now")
        cluster.fail("flock /home/k3s/push-personal-backup/lock systemctl start push-personal-backup")
        cluster.succeed("test -e /home/k3s/push-personal-backup/now/k3s/storage")
        cluster.succeed("flock /home/k3s/push-personal-backup/lock systemctl start push-personal-backup-after")
        cluster.succeed("test -e /home/k3s/push-personal-backup/now/k3s/storage")
        cluster.succeed("systemctl is-enabled push-personal-backup-after; systemctl start push-personal-backup-after")
        cluster.succeed("! test -e /home/k3s/push-personal-backup/now")

    with subtest("the backups of a deleted app stay for 30 days, and a new one of that name does not get them"):
        cluster.succeed("kubectl delete namespace p-two --timeout=120s")
        said = backup()
        assert "it was deleted" in said[ids["p-two"]]["note"], said
        outside.succeed(restic(ids["p-two"], password(ids["p-two"])) + "snapshots")
        cluster.succeed("rm -f /var/lib/push-provision/apps.json")
        cluster.succeed("push-provisioner new-personal-app p-two 3 code.example.com/ola/shop two.example.app > two.kubeconfig")
        two("keeper", ["sh", "-c", "echo new > /data/file; exec sleep 100000"])
        said = backup()
        again = f"p-two.{uid('p-two')}"
        assert set(said) == {"all", *ids.values(), again} and said[again]["saved"], said
        cluster.succeed("kubectl -n p-two delete pod keeper --grace-period=1")
        cluster.succeed("push-personal-backup restore p-two")
        assert cluster.succeed(f"cat {disk('p-two', 'data')}/file") == "new\n"
        # With a word of ours, its own repository gets the old ones. Another one never does.
        old = cluster.succeed(f"push-personal-backup list {ids['p-two']} | grep claim:data | tail -1 | cut -d' ' -f1").strip()
        cluster.succeed(f"push-personal-backup restore p-two --from {ids['p-two']} --at {old}")
        assert cluster.succeed(f"cat {disk('p-two', 'data')}/file") == "theirs\n"
        cluster.succeed("kubectl annotate namespace p-two --overwrite push.slopkit.dev/repository=eve/shop")
        assert "that backup is of" in cluster.fail(f"push-personal-backup restore p-two --from {ids['p-two']} 2>&1")
        cluster.succeed("kubectl annotate namespace p-two --overwrite push.slopkit.dev/repository=code.example.com/ola/shop")
        cluster.succeed(f"jq '.\"{ids['p-two']}\".gone = \"2026-01-01T00:00:00Z\"' /var/lib/push-personal-backup/apps.json > new.json; cp new.json /var/lib/push-personal-backup/apps.json")
        assert set(backup()) == {"all", ids["p-shop"], again}
        listed = cluster.succeed("push-personal-backup list")
        assert ids["p-two"] not in listed and ids["p-shop"] in listed and again in listed, listed

    with subtest("another address, and no key where the cluster would let everything through"):
        cluster.succeed("push-provisioner new-personal-app p-shop 2 code.example.com/ola/shop buy.example.app > shop.kubeconfig")
        assert create(shop, "p-shop", ingress(host="buy.example.app"))[0] == 0
        assert create(shop, "p-shop", ingress())[0] != 0
        cluster.fail("push-provisioner ensure-preview p-shop p-shop-rev-a")

    with subtest("all of it is there again after the node was off"):
        cluster.shutdown()
        cluster.start()
        cluster.wait_for_unit("k3s")
        for kubectl, app in ((links, "links"), (shop, "p-shop")):
            cluster.wait_until_succeeds(kubectl + f"rollout status deployment/{app} --timeout=5s", timeout=600)
            cluster.wait_until_succeeds(reach(app, "http://203.0.113.1/"), timeout=300)
        target = address("pods", "links")
        cluster.succeed(reach("links", "http://203.0.113.2:7999/hostname"))
        closed(f"http://{target}/")
  '';
}
