// real.mjs - are answers through the proxy the server's own? The same conversation with real MCP servers from npm, held
// directly and through each given lazymcp, first with an empty cache and then with a filled one.
//
//   npm ci                                        (once, in this folder)
//   node real.mjs <label>=<path of lazymcp> [...] [--only everything,memory]
//
// Every answer must be the direct one: handshake, all lists (also of capabilities the server does not have), calls,
// resources, prompts, completions, errors. With a filled cache nothing before the first call may start the server.
// What changes from run to run by itself (times, temporary folders) is blanked in all of them alike. Prints one line per
// server and way, then what differed. The first program is the one under test: exit code 0 when nothing of it differed.
// Others are shown beside it. Takes a few seconds per server.
//
// Not compared: server/discover, the 2026 era's version probe. The proxy always refuses it, whatever the server knows,
// because it replays a 2025-era handshake to every server it starts; clients then continue with `initialize`.

import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const here = import.meta.dirname;
const root = realpathSync.native(mkdtempSync(path.join(tmpdir(), 'lazymcp-real-')));

/**
 * What to ask each server after the lists, and how to start it. `folder` is a new one for every conversation, so that
 * servers that keep something start from the same nothing each time.
 * @type {Record<string, { package: string, args?: (folder: string) => string[], env?: (folder: string) => object, asks: [string, object][] }>}
 */
const servers = {
  everything: {
    package: '@modelcontextprotocol/server-everything',
    asks: [
      ['tools/call', { name: 'echo', arguments: { message: 'é, 日本, 😀 and "quotes"' } }],
      ['tools/call', { name: 'get-sum', arguments: { a: 2, b: 40 } }],
      ['tools/call', { name: 'get-tiny-image', arguments: {} }],
      ['tools/call', { name: 'get-structured-content', arguments: { location: 'New York' } }],
      ['tools/call', { name: 'no such tool', arguments: {} }],
      ['tools/call', { name: 'echo', arguments: {} }],
      ['tools/call', { name: 'echo', arguments: { message: 'long '.repeat(60_000) } }],
      ['prompts/get', { name: 'simple-prompt' }],
      ['resources/read', { uri: 'demo://resource/none' }],
      ['completion/complete', { ref: { type: 'ref/prompt', name: 'completable-prompt' }, argument: { name: 'department', value: 'E' } }],
    ],
  },
  filesystem: {
    package: '@modelcontextprotocol/server-filesystem',
    args: (folder) => [folder],
    asks: [
      ['tools/call', { name: 'list_directory', arguments: { path: '.' } }],
      ['tools/call', { name: 'read_text_file', arguments: { path: 'hello.txt' } }],
      ['tools/call', { name: 'read_text_file', arguments: { path: '../outside.txt' } }],
      ['tools/call', { name: 'directory_tree', arguments: { path: '.' } }],
    ],
  },
  memory: {
    package: '@modelcontextprotocol/server-memory',
    env: (folder) => ({ MEMORY_FILE_PATH: path.join(folder, 'memory.jsonl') }),
    asks: [
      ['tools/call', { name: 'create_entities', arguments: { entities: [{ name: 'a', entityType: 'letter', observations: ['first'] }] } }],
      ['tools/call', { name: 'read_graph', arguments: {} }],
      ['tools/call', { name: 'search_nodes', arguments: { query: 'first' } }],
    ],
  },
  'sequential-thinking': {
    package: '@modelcontextprotocol/server-sequential-thinking',
    asks: [['tools/call', { name: 'sequentialthinking', arguments: { thought: 'one', nextThoughtNeeded: false, thoughtNumber: 1, totalThoughts: 1 } }]],
  },
  'chrome-devtools': {
    package: 'chrome-devtools-mcp',
    args: () => ['--headless', '--isolated', '--no-usage-statistics', '--no-performance-crux'],
    asks: [
      ['tools/call', { name: 'new_page', arguments: { url: 'data:text/html,<title>real servers</title><h1>hello</h1>' } }],
      ['tools/call', { name: 'evaluate_script', arguments: { function: '() => document.title + 1 + 1' } }],
      ['tools/call', { name: 'list_pages', arguments: {} }],
    ],
  },
};

/** What every client may ask any server before it calls something; a server without the capability refuses. */
const lists = [
  ['tools/list', undefined], ['resources/list', {}], ['resources/templates/list', {}], ['prompts/list', {}], ['ping', undefined],
  ['tools/list', { cursor: 'no-such-page' }], ['no/such/method', {}],
];

/**
 * Blanks what differs between two runs of the same server by itself.
 * @param {string} text An answer's JSON.
 * @param {string} folder The conversation's own folder.
 * @returns {string} The same JSON with fixed words for times, folders and random names.
 */
function plain(text, folder) {
  /**
   * Writes a path as it stands inside a JSON string.
   * @param {string} value The path.
   * @returns {string} The same with doubled backslashes; twice for JSON inside JSON.
   */
  const escaped = (value) => value.replaceAll('\\', '\\\\');
  return text.replaceAll(escaped(escaped(folder)), '<folder>').replaceAll(escaped(folder), '<folder>').replaceAll(folder.replaceAll('\\', '/'), '<folder>')
    .replace(/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z/g, '<time>').replace(/\b1[789]\d{11}\b/g, '<milliseconds>').replace(/\b[0-9a-f]{32}\b/g, '<random>');
}

/**
 * Holds one conversation.
 * @param {string} name The server's name in `servers`.
 * @param {string | null} proxy The lazymcp in front of it, or null for none.
 * @param {string} [state] The folder of the proxy's cache and log; the same one again gives a warm session.
 * @returns {Promise<{ answers: [string, string][], startedBy: string | null, milliseconds: number }>} Each question with its
 *   answer, what the proxy's log says started the server, and the time to the tool list.
 */
async function converse(name, proxy, state) {
  const { package: module, args = () => [], env = () => ({}), asks } = servers[name];
  const { bin } = JSON.parse(readFileSync(path.join(here, 'node_modules', module, 'package.json'), 'utf8'));
  // Always at the same path: the folder is part of some servers' command lines, and so of the cache's fingerprint.
  const folder = path.join(root, `${name}-files`);
  rmSync(folder, { recursive: true, force: true });
  mkdirSync(folder);
  writeFileSync(path.join(folder, 'hello.txt'), 'hello from a file\n');
  const server = [process.execPath, path.join(here, 'node_modules', module, typeof bin === 'string' ? bin : Object.values(bin)[0]), ...args(folder)];
  const command = proxy ? [proxy, '--name', name, '--cache-dir', state, '--log-dir', state, '--', ...server] : server;
  const start = performance.now();
  const child = spawn(command[0], command.slice(1), { cwd: folder, env: { ...process.env, ...env(folder), TEMP: root, TMP: root, TMPDIR: root }, stdio: ['pipe', 'pipe', 'ignore'], windowsHide: true });
  const waiting = new Map();
  let buffer = '';
  child.stdout.setEncoding('utf8').on('data', (chunk) => {
    buffer += chunk;
    for (let end; (end = buffer.indexOf('\n')) >= 0; buffer = buffer.slice(end + 1)) {
      const message = JSON.parse(buffer.slice(0, end));
      if (message.method && message.id !== undefined) {
        const answer = message.method === 'roots/list' ? { result: { roots: [] } } : { error: { code: -32601, message: 'Method not found' } };
        child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: message.id, ...answer })}\n`);
      } else if (message.id !== undefined) {
        waiting.get(message.id)?.(message);
      }
    }
  });

  // A server that ends early answers nothing more; every open question says so, instead of waiting for its time limit.
  const ended = new Promise((resolve) => { child.on('exit', (code) => resolve({ error: { message: `THE PROCESS ENDED WITH CODE ${code}` } })); });
  child.stdin.on('error', () => {});
  let next = 0;
  const answers = [];
  /**
   * Asks one question and keeps the answer. A question without an answer counts as one that says so, after 45 seconds.
   * @param {string} method The method.
   * @param {object} [params] Its parameters.
   * @returns {Promise<void>} When the answer is in `answers`.
   */
  const ask = async (method, params) => {
    const id = ++next;
    const answer = new Promise((resolve) => { waiting.set(id, resolve); });
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
    const { result, error } = await Promise.race([answer, ended, sleep(45_000, { error: { message: 'NO ANSWER' } }, { ref: false })]);
    answers.push([`${method} ${JSON.stringify(params ?? {}).slice(0, 70)}`, plain(JSON.stringify(result === undefined ? { error } : { result }), folder)]);
  };
  await ask('initialize', { protocolVersion: '2025-11-25', capabilities: { roots: {} }, clientInfo: { name: 'real.mjs', version: '1' } });
  child.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');
  let milliseconds = 0;
  for (const [method, params] of lists) {
    await ask(method, params);
    milliseconds ||= performance.now() - start;
  }
  for (const [method, params] of asks) await ask(method, params);
  child.stdin.end();
  await ended;
  const log = proxy && path.join(state, `${name}.log`);
  const starts = log && existsSync(log) ? readFileSync(log, 'utf8').match(/started \([^)]*\)/g) ?? [] : [];
  return { answers, startedBy: starts.at(-1) ?? null, milliseconds };
}

const options = process.argv.slice(2);
const only = options.includes('--only') ? options[options.indexOf('--only') + 1].split(',') : Object.keys(servers);
const proxies = options.filter((text) => text.includes('=')).map((text) => [text.slice(0, text.indexOf('=')), path.resolve(text.slice(text.indexOf('=') + 1))]);
if (proxies.length === 0) {
  console.error('usage: node real.mjs <label>=<path of lazymcp> [...] [--only everything,memory]');
  process.exit(2);
}

let differences = 0;
for (const name of only) {
  const direct = await converse(name, null);
  console.log(`${name.padEnd(20)} direct         ${direct.answers.length} answers, the tool list after ${direct.milliseconds.toFixed(0)} ms`);
  for (const [label, proxy] of proxies) {
    const state = path.join(root, `${name}-${label}`);
    mkdirSync(state);
    for (const way of ['cold', 'warm']) {
      const got = await converse(name, proxy, state);
      const other = got.answers.map(([question, answer], i) => [question, direct.answers[i][1], answer]).filter(([, expected, answer]) => expected !== answer);
      // The unknown method is the first of the lists that a warm proxy cannot answer itself.
      const early = way === 'warm' && got.startedBy && !/no\/such\/method|tools\/list/.test(got.startedBy);
      if (label === proxies[0][0]) differences += other.length + (early ? 1 : 0);
      console.log(`${name.padEnd(20)} ${`${label} ${way}`.padEnd(14)} ${other.length === 0 ? 'all the same' : `${other.length} DIFFERENT`}, the tool list after ${got.milliseconds.toFixed(0)} ms, ${got.startedBy ?? 'server not started'}${early ? ', which needed no server' : ''}`);
      for (const [question, expected, answer] of other) console.log(`  ${question}\n    direct: ${expected.slice(0, 300)}\n    proxy:  ${answer.slice(0, 300)}`);
    }
  }
}

rmSync(root, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
console.log(differences === 0 ? '\nno difference' : `\n${differences} differences`);
process.exit(differences === 0 ? 0 : 1);
