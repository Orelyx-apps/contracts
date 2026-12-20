import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { build, compare, maskedSha256 } from "../scripts/reproduce.mjs";

const read = (p) => JSON.parse(readFileSync(new URL(`../${p}`, import.meta.url), "utf8"));
const launcher = read("artifacts/OrelyxLauncher.json");
const token = read("artifacts/OrelyxToken.json");
const built = build();
const names = (abi, type) => abi.filter((x) => x.type === type).map((x) => x.name);

// The runtime hash the Orelyx app and the verify repository use to recognise a coin.
const TOKEN_RUNTIME_KECCAK256 = "0xc13e2614ccd75fa31743325673fa6673fdcaadbb282e367876dc295875fc6111";

test("the sources rebuild to the Launcher artifact byte for byte", () => {
  const { checks, ok } = compare(built.launcher, launcher, ["abi", "bytecode", "runtimeLength", "immutables", "maskedRuntimeSha256"]);
  assert.ok(ok, JSON.stringify(checks));
});

test("the sources rebuild to the token artifact byte for byte", () => {
  const { checks, ok } = compare(built.token, token, ["abi", "bytecode", "runtimeLength", "runtimeKeccak256"]);
  assert.ok(ok, JSON.stringify(checks));
});

test("rebuilding twice gives the same hashes", () => {
  const again = build();
  assert.equal(again.launcher.maskedRuntimeSha256, built.launcher.maskedRuntimeSha256);
  assert.equal(again.token.runtimeKeccak256, built.token.runtimeKeccak256);
});

test("the token runtime hash is the one used to recognise coins", () => {
  assert.equal(token.runtimeKeccak256, TOKEN_RUNTIME_KECCAK256);
});

test("the Launcher has four immutables read in 19 places: pool manager, position manager, Permit2 and treasury", () => {
  assert.equal(launcher.immutables.length, 19);
  for (const [, length] of launcher.immutables) assert.equal(length, 32);
});

test("the masked hash does not depend on what is written into the immutable slots", () => {
  const a = Buffer.alloc(launcher.runtimeLength, 1);
  const b = Buffer.from(a);
  for (const [start, length] of launcher.immutables) b.fill(0x7f, start, start + length);
  assert.equal(maskedSha256(a, launcher.immutables), maskedSha256(b, launcher.immutables));
  b[0] ^= 1;
  assert.notEqual(maskedSha256(a, launcher.immutables), maskedSha256(b, launcher.immutables));
});

test("the Launcher has no owner, admin, upgrade or liquidity removal function", () => {
  const fns = names(launcher.abi, "function");
  for (const bad of ["owner", "transferOwnership", "renounceOwnership", "setTreasury", "setFee", "setCreatorBps", "upgradeTo", "removeLiquidity", "decreaseLiquidity", "transferPosition", "pause"]) {
    assert.ok(!fns.includes(bad), `unexpected function ${bad}`);
  }
});

test("the Launcher ABI is the launch, fee and hook surface", () => {
  assert.deepEqual(names(launcher.abi, "function").sort(), [
    "CREATOR_BPS", "MAX_FIRST_BUY", "SNIPE_FEE", "SNIPE_SECONDS", "SQRT_PRICE_LOWER", "SQRT_PRICE_START", "SQRT_PRICE_UPPER", "SUPPLY",
    "TICK_LOWER", "TICK_SPACING", "TICK_START", "TICK_UPPER", "TRADE_FEE", "beforeInitialize", "beforeSwap", "coins", "collect",
    "keyFor", "launch", "owedEth", "permit2", "poolManager", "positionManager", "treasury", "unlockCallback", "withdraw",
  ]);
  assert.deepEqual(names(launcher.abi, "event").sort(), ["FeesCollected", "Launched"]);
});

test("the token ABI is plain ERC-20: no owner, mint, burn, pause, blacklist or tax function", () => {
  const fns = names(token.abi, "function").sort();
  assert.deepEqual(fns, ["allowance", "approve", "balanceOf", "decimals", "name", "symbol", "totalSupply", "transfer", "transferFrom"]);
});

test("the token has no immutable slots, so every coin has the same runtime code", () => {
  const rt = readFileSync(new URL("../src/OrelyxToken.sol", import.meta.url), "utf8");
  assert.ok(!/\bimmutable\b/.test(rt.replace(/\/\/.*$/gm, "")));
});

test("the fee constants in the source: 0.9% trade fee, 99% launch fee for 6 seconds, 85% to the creator", () => {
  const src = readFileSync(new URL("../src/OrelyxLauncher.sol", import.meta.url), "utf8");
  assert.match(src, /TRADE_FEE = 9000;/);
  assert.match(src, /SNIPE_FEE = 990_000;/);
  assert.match(src, /SNIPE_SECONDS = 6;/);
  assert.match(src, /CREATOR_BPS = 8500;/);
});
