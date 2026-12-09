#!/usr/bin/env node
// Prints what one /v0/observations topic sends. Developer tool: it only reads.
//
// The channel address, the protocol version and the upgrade headers come from
// Contracts/websocket.yaml (the only contract it reads); the port and the credential come from
// the daemon registry in the data folder (Contracts/daemon-registry.schema.json).
//
//   node scripts/observe-topic.mjs <topic> [--device <id>] [--param k=v]... [--home <dir>]
//        [--seconds <n>] [--client-kind <kind>]
//
// The data folder is --home, else TRAIL_HOME, else the release folder of this Mac. Needs Node
// 22+ (global WebSocket, with the undici `headers` init option for the Authorization header).

import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const contractPath = resolve(here, "../Contracts/websocket.yaml");

function usage(message) {
  if (message) console.error(`error: ${message}`);
  console.error(
    "usage: observe-topic.mjs <topic> [--device <id>] [--param k=v]... [--home <dir>] [--seconds <n>] [--client-kind <kind>]"
  );
  process.exit(2);
}

function parseArguments(argv) {
  const options = { params: {}, seconds: 0, clientKind: "cli" };
  const positional = [];
  for (let index = 0; index < argv.length; index += 1) {
    const argument = argv[index];
    const value = () => {
      index += 1;
      if (index >= argv.length) usage(`${argument} needs a value`);
      return argv[index];
    };
    switch (argument) {
      case "--device":
        options.device = value();
        break;
      case "--home":
        options.home = value();
        break;
      case "--seconds":
        options.seconds = Number(value());
        break;
      case "--client-kind":
        options.clientKind = value();
        break;
      case "--param": {
        const pair = value();
        const separator = pair.indexOf("=");
        if (separator < 1) usage(`--param needs key=value, got ${pair}`);
        options.params[pair.slice(0, separator)] = pair.slice(separator + 1);
        break;
      }
      case "-h":
      case "--help":
        usage();
        break;
      default:
        if (argument.startsWith("--")) usage(`unknown option ${argument}`);
        positional.push(argument);
    }
  }
  if (positional.length !== 1) usage("exactly one topic is required");
  if (!Number.isFinite(options.seconds) || options.seconds < 0) usage("--seconds must be >= 0");
  options.topic = positional[0];
  return options;
}

// The contract is YAML, but the few facts needed are plain scalars at known places, so no parser
// dependency is needed; each lookup fails loudly when the contract moves.
function contractFacts(text) {
  const address = /^ {2}observations:\n {4}address:\s*(\S+)/m.exec(text)?.[1];
  const version = /^ {2}protocolVersion:\s*"?(\d+)\.(\d+)"?/m.exec(text);
  const topics = [];
  const section = text.split(/^x-trail-topics:\n/m)[1]?.split(/^\S/m)[0] ?? "";
  for (const block of section.split(/^ {2}- name: /m).slice(1)) {
    const name = block.split("\n")[0].trim();
    topics.push({
      name,
      class: /^ {4}class:\s*(\S+)/m.exec(block)?.[1],
      scope: /^ {4}scope:\s*(\S+)/m.exec(block)?.[1]
    });
  }
  const headers = [
    ...text.matchAll(/^ {4}(Authorization|Host|X-Trail-Protocol-Version):\n {6}required: true/gm)
  ].map((match) => match[1]);
  if (!address || !version || topics.length === 0) {
    throw new Error(
      `${contractPath} no longer has the observations channel facts this script reads`
    );
  }
  return { address, major: Number(version[1]), minor: Number(version[2]), topics, headers };
}

function dataHome(options) {
  if (options.home) return resolve(options.home);
  if (process.env.TRAIL_HOME) return resolve(process.env.TRAIL_HOME);
  return process.platform === "darwin"
    ? join(homedir(), "Library", "Application Support", "Trail")
    : join(process.env.XDG_DATA_HOME ?? join(homedir(), ".local", "share"), "trail");
}

const options = parseArguments(process.argv.slice(2));
const facts = contractFacts(readFileSync(contractPath, "utf8"));
const topic = facts.topics.find((candidate) => candidate.name === options.topic);
if (!topic) {
  usage(
    `unknown topic ${options.topic}; the contract has: ${facts.topics.map((t) => t.name).join(", ")}`
  );
}
if (topic.scope === "device" && !options.device)
  usage(`topic ${topic.name} is device-scoped: pass --device`);

const home = dataHome(options);
const registry = JSON.parse(readFileSync(join(home, "runtime", "registry-v1.json"), "utf8"));
const token = readFileSync(join(home, "runtime", registry.tokenRelativePath), "utf8").trim();
const url = `ws://${registry.canonicalHost}${facts.address}`;
// The daemon speaks one protocol, the contract's; a daemon of another version refuses the upgrade.
const negotiated = { major: facts.major, minor: facts.minor };
const protocolVersion = `${negotiated.major}.${negotiated.minor}`;

console.error(
  `# ${topic.name} (${topic.class}, ${topic.scope}) at ${url}, protocol ${protocolVersion}`
);

// Host is the socket's own (127.0.0.1:port, the canonical host); Authorization and the protocol
// version are the headers the contract requires on the upgrade.
const socket = new WebSocket(url, {
  headers: {
    Authorization: `Bearer ${token}`,
    "X-Trail-Protocol-Version": protocolVersion
  }
});

const subscriptionID = "observe-topic";
let timer;

socket.addEventListener("open", () => {
  socket.send(
    JSON.stringify({
      type: "observe.hello",
      version: { major: negotiated.major, minor: negotiated.minor },
      client: {
        kind: options.clientKind,
        instanceId: `observe-topic-${process.pid}`,
        name: "observe-topic.mjs"
      }
    })
  );
  const subscribe = { type: "observe.subscribe", id: subscriptionID, topic: topic.name };
  if (options.device) subscribe.deviceId = options.device;
  if (Object.keys(options.params).length > 0) subscribe.params = options.params;
  socket.send(JSON.stringify(subscribe));
  if (options.seconds > 0)
    timer = setTimeout(() => socket.close(1000, "done"), options.seconds * 1000);
});

socket.addEventListener("message", (event) => {
  console.log(typeof event.data === "string" ? event.data : "<binary message>");
});

socket.addEventListener("error", (event) => {
  console.error(`# socket error: ${event.message ?? "upgrade rejected or connection failed"}`);
});

socket.addEventListener("close", (event) => {
  clearTimeout(timer);
  console.error(`# closed ${event.code} ${event.reason}`);
  process.exit(event.code === 1000 || event.code === 1005 ? 0 : 1);
});

process.on("SIGINT", () => socket.close(1000, "interrupted"));
