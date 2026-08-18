#!/usr/bin/env node
/**
 * Reference client for the encrypted relay transport.
 *
 * Runs the exact sequence the HarmonyOS client has to run on Node, against the
 * real relay and the real daemon, so the ArkTS implementation has a known-good
 * transcript to match instead of a guess about what the daemon sends first.
 *
 * There are TWO handshakes and missing the second one looks like a relay fault:
 *
 *   1. transport  e2ee_hello -> e2ee_ready, plaintext, terminated by the relay peer
 *   2. application  hello -> server_info, encrypted, terminated by the daemon
 *
 * The daemon closes with 4001 if the application hello does not arrive within
 * HELLO_TIMEOUT_MS (15s, packages/server/src/server/websocket-server.ts:501).
 * The relay then reports 1012 "Server disconnected" to the client, which points
 * at the wrong end of the connection entirely.
 *
 * Reads pairing input from PASEO_HOME (default ~/.paseo). Only the daemon's
 * PUBLIC key is used; the secret key is never read.
 *
 *   node relay-probe.mjs [--timeout 20000] [--hold 60] [--rpc <type>] [--json]
 *
 * --hold keeps the session alive afterwards, pinging on the same 10s cadence the
 * client uses. That exercises what a bare handshake never reaches: pong
 * round-trips, and the daemon's 45s socket lease, which any inbound frame
 * renews and whose expiry closes a connection that looked healthy.
 */

import { readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import nacl from "tweetnacl";
import WebSocket from "ws";

const PASEO_HOME = process.env.PASEO_HOME ?? join(homedir(), ".paseo");
const args = process.argv.slice(2);
const timeoutMs = Number(args[args.indexOf("--timeout") + 1]) || 20000;
const holdSeconds = args.includes("--hold") ? Number(args[args.indexOf("--hold") + 1]) || 60 : 0;
const rpcType = args.includes("--rpc") ? args[args.indexOf("--rpc") + 1] : null;
const rpcBody = args.includes("--body") ? args[args.indexOf("--body") + 1] : null;
/** Without the capability the daemon fans out every agent's stream unconditionally. */
const selective = !args.includes("--no-selective");
/** Dumps the raw response payload to a file, for inspecting real content. */
const outFile = args.includes("--out") ? args[args.indexOf("--out") + 1] : null;
const shapeDepth = args.includes("--depth") ? Number(args[args.indexOf("--depth") + 1]) || 3 : 3;
const asJson = args.includes("--json");

/** Matches DaemonConnection's cadence, which is what upstream's client uses. */
const PING_INTERVAL_MS = 10000;

function readPairing() {
  const config = JSON.parse(readFileSync(join(PASEO_HOME, "config.json"), "utf8"));
  const keypair = JSON.parse(readFileSync(join(PASEO_HOME, "daemon-keypair.json"), "utf8"));
  const serverId = readFileSync(join(PASEO_HOME, "server-id"), "utf8").trim();

  const relay = config.daemon?.relay;
  if (!relay?.enabled) throw new Error("Daemon relay is not enabled in config.json");

  const endpoint = relay.publicEndpoint ?? relay.endpoint;
  const scheme = (relay.publicUseTls ?? relay.useTls) ? "wss" : "ws";
  return {
    serverId,
    daemonPublicKeyB64: keypair.publicKeyB64,
    relayUrl: `${scheme}://${endpoint}`,
  };
}

const transcript = [];
function record(direction, kind, detail) {
  const entry = { at: Date.now(), direction, kind, detail };
  transcript.push(entry);
  if (!asJson) {
    const arrow = direction === "send" ? "->" : direction === "recv" ? "<-" : "  ";
    console.log(`${arrow} ${kind}${detail ? `  ${detail}` : ""}`);
  }
}

const pairing = readPairing();
const url = `${pairing.relayUrl}/ws?serverId=${encodeURIComponent(pairing.serverId)}&role=client&v=2`;

if (!asJson) {
  console.log(`relay      ${pairing.relayUrl}`);
  console.log(`serverId   ${pairing.serverId}`);
  console.log(`daemon key ${pairing.daemonPublicKeyB64}`);
  console.log(`url        ${url}\n`);
}

const daemonPublicKey = Buffer.from(pairing.daemonPublicKeyB64, "base64");
const keyPair = nacl.box.keyPair();
const sharedKey = nacl.box.before(daemonPublicKey, keyPair.secretKey);

const socket = new WebSocket(url);
socket.binaryType = "arraybuffer";

let open = false;
let helloTimer = null;
let pingTimer = null;
let holdTimer = null;
let firstDecrypted = null;
let pingsSent = 0;
let pongsSeen = 0;

const CLIENT_ID = `paseo-harmony-probe-${Buffer.from(nacl.randomBytes(6)).toString("hex")}`;
const PROTOCOL_VERSION = 1;

function encrypt(payload) {
  const plaintext = Buffer.from(JSON.stringify(payload), "utf8");
  const nonce = nacl.randomBytes(24);
  const ciphertext = nacl.box.after(plaintext, nonce, sharedKey);
  const bundle = Buffer.alloc(nonce.length + ciphertext.length);
  Buffer.from(nonce).copy(bundle, 0);
  Buffer.from(ciphertext).copy(bundle, nonce.length);
  return bundle;
}

/** binaryCiphertext was negotiated, so ciphertext goes out as a binary frame. */
function sendEncrypted(payload) {
  const bundle = encrypt(payload);
  socket.send(bundle, { binary: true });
  record("send", `encrypted ${payload.type}`, `${bundle.length} bytes binary`);
}

function decrypt(bytes) {
  const nonce = bytes.slice(0, 24);
  const ciphertext = bytes.slice(24);
  const opened = nacl.box.open.after(ciphertext, nonce, sharedKey);
  if (!opened) throw new Error("decryption failed");
  return Buffer.from(opened);
}

function finish(code, message) {
  if (helloTimer) clearInterval(helloTimer);
  if (pingTimer) clearInterval(pingTimer);
  if (holdTimer) clearTimeout(holdTimer);
  try {
    socket.close();
  } catch {
    /* already closing */
  }
  if (asJson) {
    console.log(JSON.stringify({ ok: code === 0, message, url, transcript, firstDecrypted, pingsSent, pongsSeen }, null, 2));
  } else {
    console.log(`\n${code === 0 ? "PASS" : "FAIL"}  ${message}`);
  }
  process.exit(code);
}

const deadline = setTimeout(() => finish(1, `timed out after ${timeoutMs}ms`), timeoutMs);
deadline.unref?.();

socket.on("open", () => {
  open = true;
  record("info", "socket open", `TLS ok, subprotocol=${socket.protocol || "(none)"}`);

  const hello = JSON.stringify({
    type: "e2ee_hello",
    key: Buffer.from(keyPair.publicKey).toString("base64"),
    capabilities: { binaryCiphertext: true },
  });

  const sendHello = () => {
    socket.send(hello);
    record("send", "e2ee_hello", `${hello.length} bytes text`);
  };
  sendHello();
  helloTimer = setInterval(sendHello, 1000);
  helloTimer.unref?.();
});

socket.on("message", (data, isBinary) => {
  const bytes = Buffer.from(data);

  if (!isBinary) {
    const text = bytes.toString("utf8");

    // A text frame is either a plaintext control message (only during the
    // transport handshake) or base64 ciphertext. Non-JSON is not an error here:
    // the daemon sends base64 text frames even after negotiating
    // binaryCiphertext, so both representations must be handled on receive.
    let parsed = null;
    try {
      parsed = JSON.parse(text);
    } catch {
      parsed = null;
    }

    if (parsed?.type === "e2ee_ready") {
      if (helloTimer) clearInterval(helloTimer);
      record("recv", "e2ee_ready", JSON.stringify(parsed.capabilities ?? {}));
      sendEncrypted({
        type: "hello",
        clientId: CLIENT_ID,
        clientType: "mobile",
        protocolVersion: PROTOCOL_VERSION,
        appVersion: "harmony-probe",
        // Without this the daemon fans out agent_stream for every agent on the
        // host. Measured on a host running several agents, that is a continuous
        // stream of every tool call — matches what DaemonConnection.ets sends.
        capabilities: selective ? { selective_agent_timeline: true } : {},
      });
      return;
    }

    // After the handshake, text frames carry base64 ciphertext.
    try {
      const plaintext = decrypt(Buffer.from(text, "base64"));
      record("recv", "ciphertext (base64 text)", `${bytes.length} b64 -> ${plaintext.length} bytes`);
      handlePlaintext(plaintext);
    } catch (error) {
      record("recv", "text (not ciphertext)", `${text.slice(0, 120)} [${error.message}]`);
    }
    return;
  }

  try {
    const plaintext = decrypt(bytes);
    record("recv", "ciphertext (binary)", `${bytes.length} -> ${plaintext.length} bytes`);
    handlePlaintext(plaintext);
  } catch (error) {
    record("recv", "binary (undecryptable)", `${bytes.length} bytes [${error.message}]`);
  }
});

function handlePlaintext(plaintext) {
  const text = plaintext.toString("utf8");
  let parsed = null;
  try {
    parsed = JSON.parse(text);
  } catch {
    /* not JSON */
  }

  if (firstDecrypted === null) {
    firstDecrypted = parsed ?? text.slice(0, 2000);
    record("info", "first decrypted message", parsed ? `type=${parsed.type ?? "(none)"}` : "(non-JSON)");
  }

  const status = parsed?.message?.payload?.status ?? parsed?.payload?.status;
  const inner = parsed?.message;
  if (rpcRequestId && inner?.payload?.requestId === rpcRequestId) {
    record("recv", inner.type ?? "(no type)", `${text.length} bytes`);
    if (outFile) {
      writeFileSync(outFile, JSON.stringify(inner.payload, null, 2));
      console.log(`wrote ${outFile}`);
    }
    if (!asJson) {
      console.log(`\n--- ${inner.type} shape ---`);
      console.log(describeShape(inner.payload, 0, "payload"));
      console.log("---");
    }
    if (holdSeconds > 0) {
      rpcRequestId = null;
      startHold();
      return;
    }
    finish(0, `RPC ${inner.type} completed`);
    return;
  }

  if (inner?.type === "agent_stream") {
    const event = inner.payload?.event;
    record("recv", "agent_stream", `${event?.type ?? "?"} agent=${(inner.payload?.agentId ?? "").slice(0, 8)} seq=${inner.payload?.seq ?? "-"}`);
    return;
  }

  if (parsed?.type === "pong") {
    pongsSeen += 1;
    record("recv", "pong", `${pongsSeen}/${pingsSent}`);
    return;
  }

  if (status === "server_info") {
    record("info", "server_info", "application handshake complete");
    if (!asJson) {
      console.log(`\n--- server_info ---\n${JSON.stringify(parsed, null, 2).slice(0, 2600)}\n---`);
    }
    if (rpcType) {
      sendRpc(rpcType);
      return;
    }
    if (holdSeconds > 0) {
      startHold();
      return;
    }
    finish(0, "both handshakes completed; daemon replied with server_info");
  } else if (!asJson) {
    console.log(`   payload: ${text.slice(0, 300)}`);
  }
}

/**
 * Holds the session open on the client's ping cadence.
 *
 * Pinging is all or nothing: the daemon's lease is renewed by inbound traffic,
 * so a client that pings once and stops is worse off than one that never pings.
 */
function startHold() {
  clearTimeout(deadline);
  record("info", "holding", `${holdSeconds}s, pinging every ${PING_INTERVAL_MS / 1000}s`);

  const ping = () => {
    sendEncrypted({ type: "ping" });
    pingsSent += 1;
  };
  ping();
  pingTimer = setInterval(ping, PING_INTERVAL_MS);

  holdTimer = setTimeout(() => {
    const healthy = pongsSeen === pingsSent;
    finish(
      healthy ? 0 : 1,
      healthy
        ? `held ${holdSeconds}s with ${pongsSeen}/${pingsSent} pongs; lease renewed throughout`
        : `held ${holdSeconds}s but only ${pongsSeen}/${pingsSent} pongs came back`,
    );
  }, holdSeconds * 1000);
}

/** Describes a value's shape rather than dumping it — responses run to tens of KB. */
function describeShape(value, depth = 0, path = "") {
  const pad = "  ".repeat(depth);
  if (Array.isArray(value)) {
    const lines = [`${pad}${path}: array[${value.length}]`];
    if (value.length > 0 && depth < shapeDepth) lines.push(describeShape(value[0], depth + 1, "[0]"));
    return lines.join("\n");
  }
  if (value && typeof value === "object") {
    const keys = Object.keys(value);
    const lines = [`${pad}${path}: object {${keys.length} keys}`];
    if (depth < shapeDepth) {
      for (const key of keys.slice(0, 24)) {
        const child = value[key];
        if (child && typeof child === "object") lines.push(describeShape(child, depth + 1, key));
        else lines.push(`${pad}  ${key}: ${typeof child}${typeof child === "string" && child.length < 40 ? ` = ${JSON.stringify(child)}` : ""}`);
      }
    }
    return lines.join("\n");
  }
  return `${pad}${path}: ${typeof value}`;
}

let rpcRequestId = null;

function sendRpc(type) {
  rpcRequestId = `probe-${Buffer.from(nacl.randomBytes(6)).toString("hex")}`;
  const extra = rpcBody ? JSON.parse(rpcBody) : {};
  sendEncrypted({ type: "session", message: { type, requestId: rpcRequestId, ...extra } });
}

socket.on("close", (code, reason) => {
  record("info", "socket close", `${code} ${reason?.toString() || ""}`);
  if (holdTimer) {
    // A close during the hold is the interesting failure: the session went away
    // while we were actively keeping it alive.
    finish(1, `daemon closed during hold after ${pingsSent} pings (${code}): ${reason?.toString() || ""}`);
  } else if (!open) finish(1, `closed before open: ${code}`);
  else if (firstDecrypted === null) {
    const hint =
      code === 1012
        ? " (relay says the daemon side dropped; usually the application hello never arrived)"
        : "";
    finish(1, `closed with ${code} before any decryptable message${hint}`);
  }
});

socket.on("error", (error) => {
  record("info", "socket error", error.message);
  finish(1, error.message);
});
