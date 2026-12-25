import { Given, When, Then, type Context } from "@slopkit/hunt";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const deployNix = "test/fixtures/static-deploy.nix";
const tools = ["nix", "podman", "kubectl", "ssh"] as const;

const cleanEnv = (): NodeJS.ProcessEnv => {
  const env: NodeJS.ProcessEnv = { ...process.env };
  for (const key of Object.keys(env)) {
    if (
      key.startsWith("CI_") ||
      key === "PUSH_PREVIEW" ||
      key === "PUSH_ALLOW_NON_DEFAULT_BRANCH" ||
      key === "PUSH_CLONE_DIR" ||
      key === "PUSH_CLONE_URL" ||
      key === "KUBECONFIG" ||
      key === "VM_HOST" ||
      key === "DEPLOY_HOST" ||
      key === "DOCKER_REGISTRY" ||
      key === "GIT_COMMIT" ||
      key === "SSH_KEY"
    ) {
      delete env[key];
    }
  }
  return env;
};

const writeStub = (binDir: string, name: string, body: string) => {
  const file = path.join(binDir, name);
  writeFileSync(file, body);
  chmodSync(file, 0o755);
};

const runDeploy = (ctx: Context, extraEnv: Record<string, string>) => {
  const workDir = mkdtempSync(path.join(tmpdir(), "push-deploy-"));
  const binDir = path.join(workDir, "bin");
  const logDir = path.join(workDir, "logs");
  spawnSync("mkdir", ["-p", binDir, logDir]);

  const logFile = (tool: string) => path.join(logDir, tool);
  const stub = (tool: string, extra = "") =>
    `#!/usr/bin/env bash\necho "${tool} $*" >> "${logFile(tool)}"\n${extra}\nexit 0\n`;

  writeStub(
    binDir,
    "nix",
    `#!/usr/bin/env bash
echo "nix $*" >> "${logFile("nix")}"
if [ "$1" = eval ]; then
  printf '%s\\n' '{"name":"static","type":"static","components":{},"dockerfile":"Dockerfile","staticPaths":["index.html"],"staticRoot":"","buildCommand":"","buildPackages":["bun"],"env":{}}'
  exit 0
fi
if [ "$1" = build ]; then
  out=""
  prev=""
  for arg in "$@"; do
    if [ "$prev" = -o ]; then out="$arg"; fi
    prev="$arg"
  done
  [ -n "$out" ] || exit 1
  printf '[]' >"$out"
fi
exit 0
`,
  );
  for (const tool of ["podman", "kubectl", "ssh"]) {
    writeStub(binDir, tool, stub(tool));
  }

  const env = cleanEnv();
  env.PATH = `${binDir}:${env.PATH ?? ""}`;
  env.PUSH_FLAKE = repoRoot;
  env.CI_COMMIT_BRANCH = ctx.state.branch;
  env.CI_DEFAULT_BRANCH = ctx.state.defaultBranch;
  Object.assign(env, extraEnv);

  const result = spawnSync("bash", [path.join(repoRoot, "ci/deploy.sh"), deployNix], {
    cwd: repoRoot,
    env,
    encoding: "utf8",
  });

  const calls: Record<string, string[]> = {};
  for (const tool of tools) {
    const file = logFile(tool);
    calls[tool] = existsSync(file)
      ? readFileSync(file, "utf8")
          .split("\n")
          .filter((line) => line.length > 0)
      : [];
  }
  rmSync(workDir, { recursive: true, force: true });

  ctx.state.run = {
    status: result.status ?? 1,
    stdout: result.stdout ?? "",
    stderr: result.stderr ?? "",
    calls,
  };
};

Given(
  "a deploy checkout on branch {string} with default branch {string}",
  async (ctx: Context, branch: string, defaultBranch: string) => {
    ctx.state.branch = branch;
    ctx.state.defaultBranch = defaultBranch;
  },
);

When("I run a non-preview deploy", async (ctx: Context) => {
  runDeploy(ctx, {});
});

When("I run a preview deploy", async (ctx: Context) => {
  runDeploy(ctx, { PUSH_PREVIEW: "1" });
});

When("I run a local deploy with the non-default-branch opt-in", async (ctx: Context) => {
  runDeploy(ctx, { PUSH_ALLOW_NON_DEFAULT_BRANCH: "1" });
});

Then("the deploy is refused with a message naming the branches", async (ctx: Context) => {
  const { status, stderr } = ctx.state.run;
  if (status === 0) {
    throw new Error("expected the deploy to be refused, but it succeeded");
  }
  await ctx.expect(stderr.trim()).toMatchInlineSnapshot(`
    ERROR: refusing to deploy: branch feature-x (CI_COMMIT_BRANCH) is not the default branch main (CI_DEFAULT_BRANCH).
    Production deploys only run on the default branch; previews (PUSH_PREVIEW=1 or a review/* environment) are allowed.
    Local runs may set PUSH_ALLOW_NON_DEFAULT_BRANCH=1.
  `);
});

Then("the deploy proceeds", async (ctx: Context) => {
  const { status, stderr } = ctx.state.run;
  if (status !== 0) {
    throw new Error(`expected the deploy to proceed, but it exited ${status}: ${stderr}`);
  }
});

Then("no deploy tool runs", async (ctx: Context) => {
  const calls: Record<string, string[]> = ctx.state.run.calls;
  const ran = Object.entries(calls).filter(([, lines]) => lines.length > 0);
  if (ran.length > 0) {
    throw new Error(`expected no deploy tool to run, but got ${JSON.stringify(ran)}`);
  }
});

Then("the app is evaluated", async (ctx: Context) => {
  const calls: Record<string, string[]> = ctx.state.run.calls;
  if (!calls.nix.some((line) => line.startsWith("nix eval"))) {
    throw new Error(`expected nix eval to run, got ${JSON.stringify(calls)}`);
  }
});
