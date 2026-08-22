import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";
import { LspTestClient } from "../test/lsp_e2e/client.ts";

const ROOT_DIR = resolve(import.meta.dir, "..");
const MEASUREMENTS_DIR = join(
  ROOT_DIR,
  "caffeine_cli/test/fixtures/compiler/happy_path_single_measurements_dir",
);
const EXPECTATIONS_DIR = join(
  ROOT_DIR,
  "caffeine_cli/test/fixtures/compiler/happy_path_single_expectations",
);
const FORMAT_FIXTURE = join(MEASUREMENTS_DIR, "datadog.caffeine");

function absolute(path: string): string {
  return isAbsolute(path) ? path : resolve(process.cwd(), path);
}

async function run(binary: string, args: string[]): Promise<string> {
  const process = Bun.spawn([binary, ...args], {
    cwd: ROOT_DIR,
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(process.stdout).text(),
    new Response(process.stderr).text(),
    process.exited,
  ]);

  if (exitCode !== 0) {
    throw new Error(
      `${binary} ${args.join(" ")} exited ${exitCode}\n${stderr || stdout}`,
    );
  }

  return stdout;
}

async function smoke(binary: string, outputPath: string): Promise<void> {
  const version = await run(binary, ["--version"]);
  if (!version.startsWith("caffeine ")) {
    throw new Error(`Unexpected --version output from ${binary}: ${version}`);
  }

  const help = await run(binary, ["--help"]);
  if (!help.includes("Usage:  caffeine <command>")) {
    throw new Error(`Unexpected --help output from ${binary}`);
  }

  // Git may check text fixtures out with CRLF on Windows. Exercise the
  // formatter with canonical source so this smoke test validates the binary,
  // not the runner's checkout policy.
  const formatFixture = `${outputPath}.caffeine`;
  const source = await readFile(FORMAT_FIXTURE, "utf8");
  await writeFile(formatFixture, source.replaceAll("\r\n", "\n"));
  await run(binary, ["format", "--check", formatFixture]);
  await run(binary, [
    "compile",
    "--quiet",
    MEASUREMENTS_DIR,
    EXPECTATIONS_DIR,
    outputPath,
  ]);

  const client = new LspTestClient(ROOT_DIR, { executable: binary });
  try {
    await client.start();
    const capabilities = await client.initialize();
    if (!capabilities?.capabilities) {
      throw new Error(`LSP initialize returned no capabilities from ${binary}`);
    }
  } finally {
    await client.shutdown();
  }
}

const candidateArg = Bun.argv[2];
const referenceArg = Bun.argv[3];
if (!candidateArg || Bun.argv.length > 4) {
  throw new Error(
    "Usage: bun run scripts/smoke-compiled.ts <candidate> [reference]",
  );
}

const candidate = absolute(candidateArg);
const reference = referenceArg ? absolute(referenceArg) : undefined;
const temporaryDirectory = await mkdtemp(join(tmpdir(), "caffeine-smoke-"));

try {
  const candidateOutput = join(temporaryDirectory, "candidate.tf");
  await smoke(candidate, candidateOutput);

  if (reference) {
    const referenceOutput = join(temporaryDirectory, "reference.tf");
    await smoke(reference, referenceOutput);

    const [candidateBytes, referenceBytes] = await Promise.all([
      readFile(candidateOutput),
      readFile(referenceOutput),
    ]);
    if (!candidateBytes.equals(referenceBytes)) {
      throw new Error("Candidate compilation output differs from reference");
    }
  }

  console.log(
    reference
      ? `Compiled smoke and output parity passed: ${candidate} vs ${reference}`
      : `Compiled smoke passed: ${candidate}`,
  );
} finally {
  await rm(temporaryDirectory, { recursive: true, force: true });
}
