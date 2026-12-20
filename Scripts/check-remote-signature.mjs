#!/usr/bin/env node
// Synthetic-only cross-check against the locally installed, matching OpenClaw
// source. Imports only the pure device-auth / crypto modules, never CLI/config.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {pathToFileURL} from 'node:url';
const installed = process.argv[2] ?? '/opt/homebrew/lib/node_modules/openclaw';
const version = JSON.parse(fs.readFileSync(path.join(installed, 'package.json'))).version;
if (version !== '2026.11.1') throw Error('Reference package version must be 2026.11.1; do not silently change the wire contract.');
const directory = path.join(installed, 'dist');
const files = fs.readdirSync(directory);
const authFile = files.find(file => /^device-auth-[A-Za-z0-9_-]+\.mjs$/.test(file));
const verifyFile = files.find(file => /^ed25519-signature-[A-Za-z0-9_-]+\.mjs$/.test(file));
if (!authFile || !verifyFile) throw Error('Matching pure reference modules unavailable.');
const {n: payloadV3} = await import(pathToFileURL(path.join(directory, authFile)));
const {d: verifySignature} = await import(pathToFileURL(path.join(directory, verifyFile)));
const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const expected = JSON.parse(fs.readFileSync(path.join(root, 'Tests/Fixtures/remote-openclaw-v3.json')));
const actual = JSON.parse(fs.readFileSync(path.join(root, 'output/tests/remote-signature-crosscheck.json')));
const params = {deviceId:expected.deviceId,clientId:'gateway-client',clientMode:'ui',role:'operator',scopes:['operator.sessions.write'],signedAtMs:1793836800123,token:'synthetic-not-a-credential',nonce:'synthetic-server-challenge',platform:'darwin',deviceFamily:'Mac'};
if (payloadV3(params) !== expected.payload || actual.payload !== expected.payload) throw Error('Reference payload mismatch');
if (!verifySignature({publicKey: actual.publicKey, payload: actual.payload, signatureBase64Url: actual.signature})) throw Error('OpenClaw rejected Swift signature');
if (!verifySignature({publicKey: expected.publicKey, payload: expected.payload, signatureBase64Url: expected.signature})) throw Error('OpenClaw rejected reference signature');
console.log('PASS: OpenClaw ' + version + ' verifies Swift v3 payload and Ed25519 signature.');
const personal = JSON.parse(fs.readFileSync(path.join(root, 'output/tests/remote-personal-signature-crosscheck.json')));
if (personal.deviceId !== expected.deviceId || personal.publicKey !== expected.publicKey) throw Error('Personal sign-in changed the device identity');
if (payloadV3({...params, token:null}) !== personal.payload) throw Error('Secretless personal-auth payload mismatch');
if (!verifySignature({publicKey: personal.publicKey, payload: personal.payload, signatureBase64Url: personal.signature})) throw Error('OpenClaw rejected secretless personal-auth signature');
console.log('PASS: OpenClaw ' + version + ' verifies the same Swift identity with no auth token.');
for (const file of [authFile, verifyFile]) {
  console.log(file + ' SHA-256 ' + crypto.createHash('sha256').update(fs.readFileSync(path.join(directory,file))).digest('hex'));
}
