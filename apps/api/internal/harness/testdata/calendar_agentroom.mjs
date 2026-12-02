import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const input = [];
for await (const bytes of process.stdin) input.push(bytes);
const { entry, a, b, partial, stage } = JSON.parse(Buffer.concat(input).toString('utf8'));
const { createPersonalServer } = await import(pathToFileURL(entry).href);
const reject = [
  a.token, b.token, 'PRIVATE APPOINTMENT TITLE', 'private-calendar-id',
  'operationId', 'grantRevision', 'first-calendar', 'second-calendar',
];

function assertProjected(value) {
  const text = typeof value === 'string' ? value : JSON.stringify(value);
  for (const secret of reject) assert.ok(!text.includes(secret), 'AgentRoom retained unapproved material');
}

async function withWorkspace(run) {
  const directory = await mkdtemp(join(tmpdir(), 'roamorrow-calendar-agentroom-'));
  let app;
  try {
    app = await createPersonalServer({ dataDir: directory, port: 0 });
    await app.listen();
    const endpoint = 'http://127.0.0.1:' + app.address().port;
    const request = async (path, payload) => {
      const response = await fetch(endpoint + path, {
        ...(payload ? { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload) } : {}),
        signal: AbortSignal.timeout(5000),
      });
      const body = await response.json();
      assertProjected(body);
      return { status: response.status, body };
    };
    await run(request);
    assertProjected((await readFile(join(directory, 'personal.sqlite'))).toString('latin1'));
  } finally {
    if (app) await app.close();
    await rm(directory, { recursive: true, force: true });
  }
}

async function connect(request, grant, role) {
  const connection = await request('/api/integrations/connect', {
    url: grant.cardURL, token: grant.token, expectedType: 'a2a', clientId: 'test-calendar-agent-' + role,
  });
  assert.equal(connection.status, 201);
  assert.equal(connection.body.type, 'a2a');
  return connection.body;
}

async function inSeparateWorkspace(grant, role) {
  await withWorkspace(async request => {
    const connection = await connect(request, grant, role);
    const thread = await request('/api/threads', {
      mode: 'connection', connectionId: connection.id,
      text: '两个日历都安排好了吗？', clientId: 'test-calendar-thread',
    });
    assert.equal(thread.status, 201);
    const threadID = thread.body.id;
    const wait = async expected => {
      const deadline = Date.now() + 8500;
      while (Date.now() < deadline) {
        const receipt = await request('/api/threads/' + threadID);
        assert.equal(receipt.status, 200);
        const value = receipt.body.thread ?? receipt.body;
        assertProjected(value);
        if (value.status === expected) return value;
        if (value.status === 'failed') throw new Error('AgentRoom task failed before the expected state');
        await new Promise(resolve => setTimeout(resolve, 25));
      }
      throw new Error('AgentRoom did not reach the expected state ' + expected);
    };
    const pending = await wait('needs_input');
    const decision = pending.decisions.at(-1);
    assert.ok(decision?.id);
    const approval = await request('/api/decisions/' + decision.id, {
      choice: 'approve', version: decision.version, clientId: 'test-calendar-approve',
    });
    assert.equal(approval.status, 200);
    const receipt = await wait('completed');
    const answer = receipt.messages.at(-1).text;
    assertProjected(answer);
    if (partial) {
      assert.ok(!answer.includes('双方的日历写入均已核实'));
      assert.ok(answer.includes(role === 'owner'
        ? '此连接的日历：已写入并核实\n另一方日历：写入失败'
        : '此连接的日历：写入失败\n另一方日历：已写入并核实'));
    } else {
      assert.ok(answer.includes('双方的日历写入均已核实'));
    }
    assert.ok(answer.includes('共同空闲的 30 分钟'));
  });
}

async function withTaskTeam() {
  await withWorkspace(async request => {
    const contactFor = async (grant, role) => {
      const connection = await connect(request, grant, role);
      const created = await request('/api/contacts', {
        kind: 'agent', name: 'Calendar Agent ' + role, handle: 'calendar_' + role,
        binding: { type: 'connection', connectionId: connection.id }, clientId: 'calendar-contact-' + role,
      });
      assert.equal(created.status, 201);
      assert.ok(created.body.taskTeamIdentity);
      return created.body;
    };
    const first = await contactFor(a, 'owner');
    const second = await contactFor(b, 'peer');
    const direct = await request('/api/chats', { kind: 'direct', memberIds: [first.id], clientId: 'calendar-direct' });
    assert.equal(direct.status, 201);
    const team = await request('/api/chats/' + direct.body.id + '/task-team', {
      title: '双账号日历协调', text: '让我们的 Agent 找下周共同空闲的 30 分钟，并安排日程。', clientId: 'calendar-team',
      steps: [
        { contactId: first.id, instruction: '读取发起方确认回执', expectedIdentity: first.taskTeamIdentity },
        { contactId: second.id, instruction: '根据前序结果核对双方安排', expectedIdentity: second.taskTeamIdentity, sharePrevious: true },
      ],
    });
    assert.equal(team.status, 201);
    const deadline = Date.now() + 10000;
    while (Date.now() < deadline) {
      const receipt = await request('/api/threads/' + team.body.id);
      assert.equal(receipt.status, 200);
      const group = receipt.body.thread ?? receipt.body;
      if (group.runs.some(run => run.status === 'failed')) throw new Error('Calendar Agent team step failed');
      for (const decision of group.decisions.filter(value => value.state === 'pending')) {
        const approved = await request('/api/decisions/' + decision.id, {
          choice: 'approve', version: decision.version, clientId: 'calendar-team-approve-' + decision.id,
        });
        assert.equal(approved.status, 200);
      }
      if (group.runs.length === 2 && group.runs.every(run => run.status === 'completed')) {
        const delivered = group.messages.at(-1).text;
        if (stage === 'availability') {
          assert.ok(delivered.includes('共同空闲的 30 分钟'));
          assert.ok(delivered.includes('此连接的日历：待本人确认\n另一方日历：待本人确认'));
          assert.ok(!delivered.includes('双方的日历写入均已核实'));
        } else {
          assert.ok(delivered.includes(partial ? '此连接的日历：写入失败' : '双方的日历写入均已核实'));
          if (partial) assert.ok(!delivered.includes('双方的日历写入均已核实'));
        }
        const finished = await request('/api/chats/' + team.body.id + '/finish-task-team', { clientId: 'calendar-team-done' });
        assert.equal(finished.status, 200);
        const returned = await request('/api/threads/' + direct.body.id);
        assert.equal(returned.status, 200);
        const source = returned.body.thread ?? returned.body;
        assert.equal(source.messages.at(-1).taskTeamReceipt.threadId, team.body.id);
        return;
      }
      await new Promise(resolve => setTimeout(resolve, 25));
    }
    throw new Error('AgentRoom team did not deliver the two approved steps');
  });
}

if (stage === 'availability') {
  await withTaskTeam();
  console.log(JSON.stringify({ agentRoomWorkspaces: 1, teamHandoffs: 1, stage }));
} else {
  await inSeparateWorkspace(a, 'owner');
  await inSeparateWorkspace(b, 'peer');
  await withTaskTeam();
  console.log(JSON.stringify({ agentRoomWorkspaces: 3, approvedThreads: 2, persistedReplies: 2, teamHandoffs: 1, partial, stage }));
}
