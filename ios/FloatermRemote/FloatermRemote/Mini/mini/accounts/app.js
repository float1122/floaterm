'use strict';

// 계정 한도 mini app: GET /v1/mini/accounts through the app's bridge, drawn as bars of remaining %.
const PROBLEMS = {
  offline: '맥이랑 연결이 안 돼. 연결되면 갱신 눌러줘',
  denied: '이 폰은 권한이 없어',
  too_large: '응답이 너무 커서 못 보여줘',
  rate_limited: '조금 뒤에 다시 해줘',
  invalid: '요청이 잘못됐어',
  failed: '불러오지 못했어',
};

const list = document.getElementById('list');
const problem = document.getElementById('problem');
const updated = document.getElementById('updated');
const refresh = document.getElementById('refresh');
let loadedAt = null;

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function percent(value) {
  return typeof value === 'number' && isFinite(value) ? Math.max(0, Math.min(100, Math.round(value))) : null;
}

function meter(label, value, reset) {
  const box = el('div', 'meter');
  const head = el('div', 'meter-head');
  head.append(el('span', '', label), el('span', 'value', value === null ? '?' : value + '%'));
  const track = el('div', 'track');
  const fill = el('div', 'fill' + (value !== null && value < 20 ? ' low' : value !== null && value < 50 ? ' mid' : ''));
  fill.style.width = (value === null ? 0 : value) + '%';
  track.append(fill);
  box.append(head, track);
  if (typeof reset === 'string' && reset) box.append(el('div', 'reset', '초기화 ' + reset));
  return box;
}

function render(data) {
  list.replaceChildren();
  const accounts = Array.isArray(data && data.accounts) ? data.accounts : [];
  if (accounts.length === 0) {
    list.append(el('p', 'empty', '계정 정보가 아직 없어'));
    return;
  }
  for (const account of accounts) {
    const card = el('section', 'card');
    card.append(el('div', 'name', typeof account.name === 'string' ? account.name : '계정'));
    const five = percent(account.remaining5h);
    if (five !== null) card.append(meter('5시간', five, account.reset5h));
    card.append(meter('주간', percent(account.remaining7d), account.reset7d));
    const panes = Array.isArray(account.panes) ? account.panes.filter((name) => typeof name === 'string') : [];
    if (panes.length > 0) {
      const chips = el('div', 'panes');
      for (const name of panes) chips.append(el('span', 'pane', name));
      card.append(chips);
    }
    list.append(card);
  }
}

function ago() {
  if (!loadedAt) return;
  const minutes = Math.floor((Date.now() - loadedAt) / 60000);
  updated.textContent = minutes < 1 ? '방금 갱신' : minutes + '분 전';
}

async function load() {
  const host = window.__floatHost;
  if (!host) {
    problem.textContent = PROBLEMS.failed;
    problem.hidden = false;
    return;
  }
  refresh.disabled = true;
  try {
    const reply = await host.get('accounts');
    if (reply && reply.ok) {
      problem.hidden = true;
      render(reply.data);
      loadedAt = Date.now();
      ago();
    } else {
      problem.textContent = PROBLEMS[reply && reply.error] || PROBLEMS.failed;
      problem.hidden = false;
      if (!loadedAt) updated.textContent = '';
    }
  } catch (error) {
    problem.textContent = PROBLEMS.failed;
    problem.hidden = false;
  } finally {
    refresh.disabled = false;
  }
}

refresh.addEventListener('click', load);
setInterval(ago, 30000);
load();
