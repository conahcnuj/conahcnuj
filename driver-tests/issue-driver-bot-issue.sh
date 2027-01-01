#!/usr/bin/env bash
# issue-driver.yml / auto-drive.yml bot-authored issue guard test (offline).
#
# A provider outage makes the driver file an environment-failure bug report
# issue. If that issue starts another auto-drive run, every round dies on the
# same outage and files yet another report, chaining #193 -> #1138 -> #1140.
# Bot-authored issues must therefore be skipped by `issues: opened` unless they
# carry the `self-improvement` label (the weekly findings loop's only entry).
# Manual dispatch and explicit workflow_call with a number still drive issues.
# The caller template carries the same guard for callers pinned to an older
# reusable workflow.
#
# Evaluates the actual `if:` expressions from both YAML files against a truth
# table of simulated GitHub event payloads. No secrets, no network.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
WORKFLOW="${REPO}/.github/workflows/issue-driver.yml"
TEMPLATE="${REPO}/.github/workflow-templates/auto-drive.yml"

[[ -f "${WORKFLOW}" ]] || { echo "FAIL: missing ${WORKFLOW}" >&2; exit 1; }
[[ -f "${TEMPLATE}" ]] || { echo "FAIL: missing ${TEMPLATE}" >&2; exit 1; }

node - "${WORKFLOW}" "${TEMPLATE}" <<'JS'
const fs = require('fs');

function extractIf(path) {
  const lines = fs.readFileSync(path, 'utf8').split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const m = /^(\s+)if:\s*>-?\s*$/.exec(lines[i]);
    if (!m) continue;
    const indent = m[1].length;
    const out = [];
    for (let j = i + 1; j < lines.length; j++) {
      if (!lines[j].trim()) continue;
      const lineIndent = lines[j].length - lines[j].trimStart().length;
      if (lineIndent <= indent) break;
      out.push(lines[j].trim());
    }
    return out.join(' ');
  }
  throw new Error('no folded job-level if: in ' + path);
}

function tokenize(expr) {
  const re = /^(\|\||&&|==|!=|\(|\)|,|!)|^'((?:[^']|'')*)'|^([A-Za-z_][A-Za-z0-9_.*[\]]*)/;
  const tokens = [];
  let pos = 0;
  while (pos < expr.length) {
    if (/\s/.test(expr[pos])) { pos++; continue; }
    const m = re.exec(expr.slice(pos));
    if (!m) throw new Error('cannot tokenize at ' + pos + ' in ' + expr);
    if (m[1] !== undefined) tokens.push({ kind: 'OP', value: m[1] });
    else if (m[2] !== undefined) tokens.push({ kind: 'STR', value: m[2].replace(/''/g, "'") });
    else tokens.push({ kind: 'WORD', value: m[3] });
    pos += m[0].length;
  }
  return tokens;
}

function parse(expr, ctx) {
  const tokens = tokenize(expr);
  let i = 0;
  const peek = () => tokens[i] || null;
  const take = () => {
    const tok = tokens[i++];
    if (!tok) throw new Error('unexpected end of expression');
    return tok;
  };
  const isOp = (op) => peek() && peek().kind === 'OP' && peek().value === op;

  function resolve(path) {
    let cur = ctx;
    for (const raw of path.split('.')) {
      const idx = /^([^[]+)\[(\d+)\]$/.exec(raw);
      const part = idx ? idx[1] : raw;
      if (Array.isArray(cur)) {
        if (part === '*') continue;
        const mapped = cur.map((item) => item && typeof item === 'object' ? item[part] : undefined);
        cur = mapped.length === 1 ? mapped[0] : mapped;
      } else if (cur && typeof cur === 'object') {
        cur = part === '*' ? Object.values(cur) : cur[part];
      } else {
        return undefined;
      }
      if (idx) cur = Array.isArray(cur) ? cur[Number(idx[2])] : undefined;
      if (cur === undefined || cur === null) return null;
    }
    return cur === undefined ? null : cur;
  }

  function orExpr() {
    let val = andExpr();
    while (isOp('||')) { take(); const rhs = andExpr(); val = Boolean(val) || Boolean(rhs); }
    return val;
  }
  function andExpr() {
    let val = cmpExpr();
    while (isOp('&&')) { take(); const rhs = cmpExpr(); val = Boolean(val) && Boolean(rhs); }
    return val;
  }
  function cmpExpr() {
    let val = unary();
    while (peek() && peek().kind === 'OP' && (peek().value === '==' || peek().value === '!=')) {
      const op = take().value;
      const rhs = unary();
      val = op === '==' ? val === rhs : val !== rhs;
    }
    return val;
  }
  function unary() {
    if (isOp('!')) { take(); return !Boolean(unary()); }
    return primary();
  }
  function primary() {
    const tok = take();
    if (tok.kind === 'OP' && tok.value === '(') {
      const val = orExpr();
      if (!isOp(')')) throw new Error('missing closing parenthesis');
      take();
      return val;
    }
    if (tok.kind === 'STR') return tok.value;
    if (tok.kind === 'WORD') {
      if (tok.value === 'true' || tok.value === 'false' || tok.value === 'null') {
        return { true: true, false: false, null: null }[tok.value];
      }
      if (isOp('(')) {
        take();
        const args = [];
        if (!isOp(')')) {
          args.push(orExpr());
          while (isOp(',')) { take(); args.push(orExpr()); }
        }
        if (!isOp(')')) throw new Error('missing closing parenthesis in call');
        take();
        if (tok.value === 'contains') {
          const [hay, needle] = args;
          return (Array.isArray(hay) || typeof hay === 'string') && hay.includes(needle);
        }
        throw new Error('unknown function ' + tok.value);
      }
      return resolve(tok.value);
    }
    throw new Error('unexpected token ' + JSON.stringify(tok));
  }
  const result = Boolean(orExpr());
  if (i !== tokens.length) throw new Error('unexpected trailing token ' + JSON.stringify(tokens[i]));
  return result;
}

function ctxFor(eventName, event = {}) {
  return { github: { event_name: eventName, repository: 'conahcnuj/conahcnuj', event }, inputs: { number: '' } };
}
function issue(userType = 'User', labels = []) {
  return { issue: { number: 1140, user: { type: userType }, labels: labels.map((name) => ({ name })) } };
}
function review(userType = 'User', state = 'changes_requested') {
  return {
    pull_request: { state: 'open', head: { repo: { full_name: 'conahcnuj/conahcnuj' } } },
    review: { user: { type: userType }, state },
  };
}
function runFailure() {
  return { workflow_run: {
    conclusion: 'failure', event: 'pull_request',
    head_repository: { full_name: 'conahcnuj/conahcnuj' },
    pull_requests: [{ number: 1139 }],
  } };
}

const cases = [
  ['human issue', 'issues', issue(), {}, true, true],
  ['bot bug report issue', 'issues', issue('Bot', ['bug', 'os/ubuntu']), {}, false, false],
  ['bot self-improvement issue', 'issues', issue('Bot', ['self-improvement']), {}, true, true],
  ['human self-improvement issue', 'issues', issue('User', ['self-improvement']), {}, true, true],
  ['workflow_dispatch', 'workflow_dispatch', {}, {}, true, true],
  ['workflow_run CI failure', 'workflow_run', runFailure(), {}, true, null],
  ['workflow_run CI success', 'workflow_run', { workflow_run: { conclusion: 'success' } }, {}, false, null],
  ['human PR review', 'pull_request_review', review(), {}, true, true],
  ['bot PR review', 'pull_request_review', review('Bot'), {}, false, false],
  ['approved PR review', 'pull_request_review', review('User', 'approved'), {}, false, false],
];

const wfExpr = extractIf(process.argv[2]);
const tplExpr = extractIf(process.argv[3]);
for (const [name, eventName, event, inputs, wfExpected, tplExpected] of cases) {
  const ctx = ctxFor(eventName, event);
  Object.assign(ctx.inputs, inputs);
  const got = parse(wfExpr, ctx);
  if (got !== wfExpected) throw new Error('issue-driver.yml: ' + name + ': got ' + got + ', want ' + wfExpected);
  if (tplExpected !== null) {
    const gotTpl = parse(tplExpr, ctx);
    if (gotTpl !== tplExpected) throw new Error('auto-drive.yml: ' + name + ': got ' + gotTpl + ', want ' + tplExpected);
  }
}
const callCtx = ctxFor('workflow_call');
callCtx.inputs.number = '1140';
if (!parse(wfExpr, callCtx)) throw new Error('issue-driver.yml: workflow_call with number must run');
console.log('bot-authored issue guard truth table passed');
JS

echo "issue-driver bot-issue guard passed"
