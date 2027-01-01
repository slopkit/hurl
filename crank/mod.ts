/**
 * Puts apps on a cluster with SlopKit Push: what is on the default branch, and
 * a copy of every Thread. Both take what `deploy.nix` says.
 *
 * @module
 */
import { define, nix, sh, ui, z, type Command, type Secret, type Shell } from "jsr:@slopkit/crank@^0.1";
import { preview as previewed } from "jsr:@slopkit/crank@^0.1/pile";

const VERSION = "ca1b8cf66b04bd95c48173e6e68e5900cc0d9c51";
const shell: Shell = nix("kubectl", "jq", "curl", "openssh", "buildah", "rclone", "zstd");
const has = ["nix-build", "image-build"] as const;

interface Where { readonly domain: string; readonly manifest: string; readonly push: string; readonly from?: string | undefined; readonly provisioner?: string | undefined; readonly files: readonly string[] }

/**
 * `sh`, with these secrets in its environment. A Crank before crank-read 0.1.2
 * gives `env` to the command of a step and not to its `stop` and `sleep`.
 */
function naming(env: readonly Secret[]) {
  return (text: TemplateStringsArray, ...values: Parameters<typeof sh>[1][]): Command => {
    const raw = env.length === 0 ? text.raw : [...env.map((_, i) => (i === 0 ? ": " : " ")), `\n${text.raw[0]}`, ...text.raw.slice(1)];
    return sh(Object.assign([...raw], { raw }), ...env, ...values);
  };
}

/** Runs Push's own script, the one that GitLab's jobs run too. */
function script<T extends "any code" | "agreed code">(what: "deploy" | "sleep" | "stop", o: Where, kubeconfig: Secret<T> | undefined, copy = false, env: readonly Secret<T>[] = []): Command<T> {
  const key = kubeconfig ?? "";
  return naming(env)`push="$(mktemp -d)/push"
from=${o.from ?? ""}
git clone --quiet "$PILE_URL/\${from:-$PILE_ORG/push}.git" "$push"
git -C "$push" -c advice.detachedHead=false checkout --quiet ${o.push}
export PILE_OUTPUT="\${PILE_OUTPUT:-$(mktemp)}" name="\${PILE_ENVIRONMENT:-}"
# Push deploys a branch only as \`review/…\`. Pile puts the name of the step before that of the branch.
[ -z ${copy ? "yes" : ""} ] || export PILE_ENVIRONMENT="review/\${name#preview-}"
DEPLOY_NIX=${o.manifest} PUSH_ROOT_DOMAIN=${o.domain} PUSH_PROVISION_URL=${o.provisioner ?? ""} PUSH_SECRET_FILES=${o.files.join(" ")} DEPLOY_KUBECONFIG=${key} bash "$push/ci/run-pile.sh" ${what}
said() { sed -n "s/^$1=//p" "$PILE_OUTPUT" | tail -n 1; }
jq -cn --arg url "$(said url)" --arg copied "$(said data_copied_at)" '{url: $url} + if $copied == "" then {} else {dataCopiedAt: $copied} end'` as Command<T>;
}

/** Puts what is on the default branch on the cluster, and waits until it is up. */
export const deploy = define({
  name: "@slopkit/push/deploy",
  about: "Puts the app on the cluster and waits until it is up",
  inputs: {
    url: z.url({ protocol: /^https$/ }).describe("Where the app is"),
    domain: z.string().min(1).describe("Apps without an address of their own get a name below it"),
    manifest: z.string().default("deploy.nix"),
    push: z.string().default(VERSION).describe("Tag or commit of Push that deploys it"),
    from: z.string().regex(/^[a-z0-9-]+\/[a-z0-9._-]+$/).optional().describe("Organisation and repository with Push, such as `acme/push`, when that is not `push` of your own Organisation. Everybody has to be able to read it"),
    files: z.array(z.string()).default([]).describe("Names of secrets in `env` that the app's build wants as files"),
  },
  needs: { kubeconfig: "agreed code" },
  run: (given, use) => script("deploy", given, use.kubeconfig),
  url: ({ url }) => url as `https://${string}`,
  // `reads` names repositories of the own Organisation. Another one's has to be open anyway.
  options: ({ url, from }) => ({ in: shell, timeout: "1h", machine: { has }, reads: from === undefined ? ["push"] : [], alone: `push ${url}` }),
  views: {
    setup: (f) => ui.stack(ui.input("Address", f.url), ui.input("Domain", f.domain), ui.input("Manifest", f.manifest), ui.input("Version of Push", f.push), ui.input("Repository of Push", f.from)),
    status: () => ui.text("Puts the app on the cluster"),
  },
});

/**
 * A copy of the app for a Thread, gone when the Thread ends. Code of every
 * Thread can read what is given here, so `kubeconfig` may do no more than
 * previews need. With a `provisioner` it is not needed at all.
 */
export const preview = (o: {
  readonly domain: string;
  readonly manifest?: string;
  readonly push?: string;
  readonly kubeconfig?: Secret<"any code">;
  /** Makes the previews and hands out a key for each. It wants PUSH_PROVISION_TOKEN in `env`. */
  readonly provisioner?: string;
  /** Secrets that the app itself needs. */
  readonly env?: readonly Secret<"any code">[];
  /** Names of those that the app's build wants as files. */
  readonly files?: readonly string[];
  /** What else the machine has to have, such as a way to the provisioner. */
  readonly has?: readonly string[];
}): ReturnType<typeof previewed> => {
  const where: Where = { domain: o.domain, manifest: o.manifest ?? "deploy.nix", push: o.push ?? VERSION, provisioner: o.provisioner, files: o.files ?? [] };
  return previewed(script("deploy", where, o.kubeconfig, true), {
    stop: script("stop", where, o.kubeconfig, true, o.env), sleep: script("sleep", where, o.kubeconfig, true, o.env), in: shell, timeout: "1h", machine: { has: [...has, ...(o.has ?? [])] }, reads: ["push"], env: o.env ?? [],
  });
};
