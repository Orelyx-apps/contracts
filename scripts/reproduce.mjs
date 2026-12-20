// Rebuild src/OrelyxLauncher.sol and src/OrelyxToken.sol with the pinned compiler and compare them with artifacts/.
// Usage:
//   npm ci && npm run reproduce                              exit code 0 = identical, 1 = different
//   npm run reproduce:onchain                                also compare with the Launcher deployed on Robinhood Chain
//   node scripts/reproduce.mjs --onchain [address] [4663]    another address or chain
//   node scripts/reproduce.mjs --write                       regenerate artifacts/ (for a new build)
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { keccak256 } from "viem";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const require = createRequire(import.meta.url);

export const DEPLOYED = {
  4663: { launcher: "0xc443BE67e2DAfCf19b9Cdbbf41B65e9C5930A080", rpc: "https://rpc.mainnet.chain.robinhood.com" },
};

const FILES = ["OrelyxToken.sol", "OrelyxLauncher.sol"];

/**
 * Compile with the exact settings of the deployed build: 0.8.26, optimizer 200 runs, EVM paris. The sources are named
 * without a folder (as at deploy time) because the file names are part of the metadata hash at the end of the bytecode.
 */
export function build() {
  const solc = require("solc");
  const input = {
    language: "Solidity",
    sources: Object.fromEntries(FILES.map((f) => [f, { content: readFileSync(join(root, "src", f), "utf8") }])),
    settings: {
      optimizer: { enabled: true, runs: 200 },
      evmVersion: "paris",
      outputSelection: { "*": { "*": ["abi", "evm.bytecode.object", "evm.deployedBytecode.object", "evm.deployedBytecode.immutableReferences"] } },
    },
  };
  const findImports = (path) => {
    try {
      return { contents: readFileSync(require.resolve(path), "utf8") };
    } catch {
      return { error: `Not found: ${path}` };
    }
  };
  const out = JSON.parse(solc.compile(JSON.stringify(input), { import: findImports }));
  const errors = (out.errors ?? []).filter((e) => e.severity === "error");
  if (errors.length) throw new Error(errors.map((e) => e.formattedMessage).join("\n"));

  const l = out.contracts["OrelyxLauncher.sol"].OrelyxLauncher;
  const t = out.contracts["OrelyxToken.sol"].OrelyxToken;
  const launcherImmutables = flatten(l.evm.deployedBytecode.immutableReferences);
  const launcherRuntime = Buffer.from(l.evm.deployedBytecode.object, "hex");
  const tokenRuntime = Buffer.from(t.evm.deployedBytecode.object, "hex");
  return {
    compiler: solc.version(),
    launcher: {
      abi: l.abi,
      bytecode: `0x${l.evm.bytecode.object}`,
      runtimeLength: launcherRuntime.length,
      immutables: launcherImmutables,
      maskedRuntimeSha256: maskedSha256(launcherRuntime, launcherImmutables),
    },
    token: {
      abi: t.abi,
      bytecode: `0x${t.evm.bytecode.object}`,
      runtimeLength: tokenRuntime.length,
      runtimeKeccak256: keccak(tokenRuntime),
    },
  };
}

function flatten(refs) {
  return Object.values(refs).flat().map(({ start, length }) => [start, length]).sort((a, b) => a[0] - b[0]);
}

/** SHA-256 of the runtime code with the immutable slots zeroed: the same for every deployment of the build. */
export function maskedSha256(runtime, immutables) {
  const bytes = Buffer.from(runtime);
  for (const [start, length] of immutables) bytes.fill(0, start, start + length);
  return createHash("sha256").update(bytes).digest("hex");
}

function keccak(bytes) {
  return keccak256(`0x${bytes.toString("hex")}`);
}

export function compare(built, artifact, fields) {
  const checks = Object.fromEntries(fields.map((f) => [f, JSON.stringify(built[f]) === JSON.stringify(artifact[f])]));
  return { checks, ok: Object.values(checks).every(Boolean) };
}

const LAUNCHER_FIELDS = ["abi", "bytecode", "runtimeLength", "immutables", "maskedRuntimeSha256"];
const TOKEN_FIELDS = ["abi", "bytecode", "runtimeLength", "runtimeKeccak256"];

async function onchain(built, address, chainId) {
  const rpc = DEPLOYED[chainId]?.rpc;
  if (!rpc) throw new Error(`No RPC known for chain ${chainId}. Known: ${Object.keys(DEPLOYED).join(", ")}`);
  const res = await fetch(rpc, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getCode", params: [address, "latest"] }),
    signal: AbortSignal.timeout(15_000),
  });
  const { result, error } = await res.json();
  if (error) throw new Error(error.message);
  const code = Buffer.from(String(result).slice(2), "hex");
  return {
    length: code.length,
    sha: code.length === built.launcher.runtimeLength ? maskedSha256(code, built.launcher.immutables) : null,
  };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  const built = build();
  if (args.includes("--write")) {
    const { compiler, launcher, token } = built;
    writeFileSync(join(root, "artifacts/OrelyxLauncher.json"), JSON.stringify({ compiler, ...launcher }, null, 2) + "\n");
    writeFileSync(join(root, "artifacts/OrelyxToken.json"), JSON.stringify({ compiler, ...token }, null, 2) + "\n");
    console.log("Wrote artifacts/OrelyxLauncher.json and artifacts/OrelyxToken.json");
    process.exit(0);
  }
  const launcher = JSON.parse(readFileSync(join(root, "artifacts/OrelyxLauncher.json"), "utf8"));
  const token = JSON.parse(readFileSync(join(root, "artifacts/OrelyxToken.json"), "utf8"));
  const l = compare(built.launcher, launcher, LAUNCHER_FIELDS);
  const t = compare(built.token, token, TOKEN_FIELDS);
  console.log(`compiler  ${built.compiler}`);
  console.log(`launcher  sha256 ${built.launcher.maskedRuntimeSha256}`);
  console.log(`token     keccak256 ${built.token.runtimeKeccak256}`);
  for (const [label, r] of [["launcher", l], ["token", t]]) {
    for (const [name, same] of Object.entries(r.checks)) console.log(`${same ? "match   " : "DIFFERS "} ${label}.${name}`);
  }
  let ok = l.ok && t.ok;
  if (args.includes("--onchain")) {
    const rest = args.filter((a) => a !== "--onchain");
    const chainId = Number(rest[1] ?? 4663);
    const address = rest[0] ?? DEPLOYED[chainId]?.launcher;
    try {
      const c = await onchain(built, address, chainId);
      const same = c.sha === built.launcher.maskedRuntimeSha256;
      console.log(`${same ? "match   " : "DIFFERS "} onchain ${address} on ${chainId} (${c.length} bytes)`);
      ok = ok && same;
    } catch (e) {
      console.error(`Could not read ${address} on ${chainId}: ${e.message.split("\n")[0]}`);
      process.exit(2);
    }
  }
  console.log(ok ? "Reproduced: the sources build to the artifacts." : "Not reproduced.");
  process.exit(ok ? 0 : 1);
}
