#!/usr/bin/env node
/**
 * Builds a pairing offer for the local daemon.
 *
 * Reads identity from PASEO_HOME (default ~/.paseo) rather than taking it as an
 * argument, so a real serverId and daemon key never end up in a shell history,
 * a script, or this repository. The output IS a credential: anyone holding it
 * can open an encrypted channel to the daemon.
 *
 *   node make-offer.mjs            # print the pairing URL
 *   node make-offer.mjs --json     # print the decoded payload too
 */

import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const PASEO_HOME = process.env.PASEO_HOME ?? join(homedir(), ".paseo");

const config = JSON.parse(readFileSync(join(PASEO_HOME, "config.json"), "utf8"));
const keypair = JSON.parse(readFileSync(join(PASEO_HOME, "daemon-keypair.json"), "utf8"));
const serverId = readFileSync(join(PASEO_HOME, "server-id"), "utf8").trim();

const relay = config.daemon?.relay;
if (!relay?.enabled) {
  console.error("Daemon relay is not enabled in config.json — a HarmonyOS client has no other route.");
  process.exit(1);
}

// The same defaults the daemon applies (server/pairing-offer.ts): a config that only says
// `enabled` relays through Paseo's public relay, and only that relay implies TLS.
const DEFAULT_RELAY_ENDPOINT = "relay.paseo.sh:443";
const relayEndpoint = relay.endpoint ?? DEFAULT_RELAY_ENDPOINT;
const relayUseTls = relay.useTls ?? relayEndpoint === DEFAULT_RELAY_ENDPOINT;

const payload = {
  v: 2,
  serverId,
  daemonPublicKeyB64: keypair.publicKeyB64,
  relay: {
    endpoint: relay.publicEndpoint ?? relayEndpoint,
    useTls: relay.publicUseTls ?? relayUseTls,
  },
};

const fragment = Buffer.from(JSON.stringify(payload))
  .toString("base64")
  .replace(/\+/g, "-")
  .replace(/\//g, "_")
  .replace(/=+$/, "");

const baseUrl = (config.app?.baseUrl ?? "https://app.paseo.sh").replace(/\/+$/, "");
const url = `${baseUrl}/#offer=${fragment}`;

if (process.argv.includes("--json")) {
  console.log(JSON.stringify({ url, payload }, null, 2));
} else {
  console.log(url);
}
