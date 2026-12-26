import { spawnSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { When, Then } from "@slopkit/hunt";

// Push is a library and CI component, not a running site: the Steps evaluate
// deploy.nix files straight from this checkout, the way deploy validation and
// manifest generation do.
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");

interface Evaluation {
  entry: "validation" | "manifests";
  fixture: string;
  ok: boolean;
  output: string;
  app?: { name: string; type: string; env: Record<string, string> };
}

let resolvedNixpkgs: string | undefined;

function resolveNixpkgs(): string {
  if (resolvedNixpkgs) return resolvedNixpkgs;
  const result = spawnSync(
    "nix",
    [
      "eval",
      "--impure",
      "--raw",
      "--expr",
      `(builtins.getFlake "${root}").inputs.nixpkgs.outPath`,
    ],
    { cwd: root, encoding: "utf8", timeout: 120_000 },
  );
  if (result.status !== 0) {
    throw new Error(`could not resolve nixpkgs input: ${result.stderr}`);
  }
  resolvedNixpkgs = result.stdout.trim();
  return resolvedNixpkgs;
}

function nixEnv(extra: Record<string, string> = {}): NodeJS.ProcessEnv {
  const nixpkgs = resolveNixpkgs();
  const nixPath = process.env.NIX_PATH
    ? `${process.env.NIX_PATH}:nixpkgs=${nixpkgs}`
    : `nixpkgs=${nixpkgs}`;
  return { ...process.env, ...extra, NIX_PATH: nixPath };
}

function evaluate(
  entry: Evaluation["entry"],
  fixture: string,
  extraEnv: Record<string, string> = {},
): Evaluation {
  const abs = path.join(root, fixture);
  const expression =
    entry === "validation"
      ? `let push = builtins.getFlake "${root}"; d = push.lib.x86_64-linux.listDeployApp (/. + "${abs}"); in builtins.toJSON { inherit (d) name type env; }`
      : `let push = builtins.getFlake "${root}"; r = (push.lib.x86_64-linux.mkAppEval { deployNix = /. + "${abs}"; }).config.kubernetes.result; in builtins.toJSON (builtins.length (r.objects or r))`;
  const result = spawnSync(
    "nix",
    ["eval", "--impure", "--raw", "--expr", expression],
    {
      cwd: root,
      encoding: "utf8",
      timeout: 180_000,
      env: nixEnv(extraEnv),
    },
  );
  const raw = `${result.stdout ?? ""}${result.stderr ?? ""}`;
  const ok = result.status === 0;
  let output: string;
  if (ok) {
    output = (result.stdout ?? "").trim();
  } else {
    const cleaned = raw
      .replaceAll(root, "<repo>")
      .replace(/\u001b\[[0-9;]*m/g, "");
    const errors = cleaned
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => /^error:\s+\S/.test(line));
    output = errors.length > 0 ? errors[errors.length - 1] : cleaned.trim();
  }
  const evaluation: Evaluation = { entry, fixture, ok, output };
  if (ok && entry === "validation") {
    evaluation.app = JSON.parse(output);
  }
  return evaluation;
}

function lastEvaluation(ctx: { state: Record<string, unknown> }): Evaluation {
  const evaluation = ctx.state.evaluation as Evaluation | undefined;
  if (!evaluation) throw new Error("no deploy.nix evaluation has run in this Scenario");
  return evaluation;
}

When("Push evaluates the deploy.nix {string}", async (ctx, fixture: string) => {
  const evaluation = evaluate("validation", fixture);
  ctx.state.evaluation = evaluation;
  ctx.log(
    `${evaluation.ok ? "accepted" : "refused"} ${fixture}: ${evaluation.output}`,
  );
});

When(
  "Push evaluates the deploy.nix {string} with {string} set to {string}",
  async (ctx, fixture: string, name: string, value: string) => {
    const evaluation = evaluate("validation", fixture, { [name]: value });
    ctx.state.evaluation = evaluation;
    ctx.log(
      `${evaluation.ok ? "accepted" : "refused"} ${fixture}: ${evaluation.output}`,
    );
  },
);

When(
  "Push generates manifests for the deploy.nix {string}",
  async (ctx, fixture: string) => {
    const evaluation = evaluate("manifests", fixture);
    ctx.state.evaluation = evaluation;
    ctx.log(
      `${evaluation.ok ? "rendered" : "refused"} ${fixture}: ${evaluation.output}`,
    );
  },
);

Then("the app is named {string}", async (ctx, name: string) => {
  const evaluation = lastEvaluation(ctx);
  if (!evaluation.ok) {
    throw new Error(`expected deploy.nix to evaluate, got: ${evaluation.output}`);
  }
  if (evaluation.app?.name !== name) {
    throw new Error(
      `expected app.name '${name}', got '${evaluation.app?.name ?? "<none>"}'`,
    );
  }
  await ctx.expect({ ok: true, app: evaluation.app }).toMatchSnapshot("evaluation");
});

Then(
  "the app environment has {string} set to {string}",
  async (ctx, name: string, value: string) => {
    const evaluation = lastEvaluation(ctx);
    if (!evaluation.ok) {
      throw new Error(`expected deploy.nix to evaluate, got: ${evaluation.output}`);
    }
    const got = evaluation.app?.env?.[name];
    if (got !== value) {
      throw new Error(`expected app.env.${name} '${value}', got '${got ?? "<unset>"}'`);
    }
  },
);

Then("evaluation fails naming {string}", async (ctx, needle: string) => {
  const evaluation = lastEvaluation(ctx);
  if (evaluation.ok) {
    throw new Error(`expected evaluation to fail, but it succeeded: ${evaluation.output}`);
  }
  if (!evaluation.output.includes(needle)) {
    throw new Error(
      `expected error to name ${JSON.stringify(needle)}, got: ${evaluation.output}`,
    );
  }
  await ctx.expect({ ok: false, error: evaluation.output }).toMatchSnapshot("evaluation");
});

Then("the error names the deploy.nix", async (ctx) => {
  const evaluation = lastEvaluation(ctx);
  if (!evaluation.ok) {
    const expected = `<repo>/${evaluation.fixture}`;
    if (!evaluation.output.includes(expected)) {
      throw new Error(
        `expected error to name ${expected}, got: ${evaluation.output}`,
      );
    }
  }
});
