// Multi-agent coordination demo — two agents on the same project.
// Agent A opens a bug. Agent B (running tests in parallel) sees the
// event over WebSocket, attaches its test failure log as additional
// description, and announces the patch.
//
// Run: node multi-agent-coord.js
// Requires: node 22+ (built-in WebSocket) or `npm i ws`.

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';

const supportDir = path.join(os.homedir(), 'Library/Application Support/ClaudeElite');
const api = JSON.parse(fs.readFileSync(path.join(supportDir, 'api.json'), 'utf8'));
const token = fs.readFileSync(path.join(supportDir, 'api-token.txt'), 'utf8').trim();

const wsUrl = api.baseUrl.replace(/^http/, 'ws') + '/v1/ws?token=' + token + '&kinds=bug';

function makeAgent(name) {
  const ws = new WebSocket(wsUrl);
  ws.onopen = () => console.log(`[${name}] connected`);
  ws.onmessage = (evt) => {
    const msg = JSON.parse(evt.data);
    console.log(`[${name}] <-`, msg);

    if (name === 'B' && msg.type === 'event'
        && msg.event.type === 'ticket.created' && msg.event.kind === 'bug') {
      const id = msg.event.shortId;
      console.log(`[${name}] adding repro context to ${id}`);
      ws.send(JSON.stringify({
        type: 'patch', ref: 'b1', id,
        fields: { description: 'Agent B observed: 3 unit tests failing in /tests/ws.spec.ts' }
      }));
    }
  };
  return ws;
}

const a = makeAgent('A');
const b = makeAgent('B');

// Agent A opens a bug after both sockets settle.
setTimeout(() => {
  a.send(JSON.stringify({
    type: 'create', ref: 'a1',
    ticket: {
      kind: 'bug',
      title: 'WebSocket framer drops frames at high throughput',
      description: 'Repro: spam 1000 patches in 100ms.',
      priority: 'high'
    }
  }));
}, 500);
