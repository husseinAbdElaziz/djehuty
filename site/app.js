const $ = (selector, from = document) => from.querySelector(selector);
const escapeRegExp = text => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
// A full address, because the page can change without a reload
const root = new URL(document.documentElement.dataset.root || './', location).href;
$('link[rel=icon]').href = root + 'icon-small.png';

// The theme follows the system. A click picks the other one, and the next click follows the system again.
const dark = matchMedia('(prefers-color-scheme: dark)');
$('.theme').onclick = () => {
  const system = dark.matches ? 'dark' : 'light', chosen = document.documentElement.dataset;
  chosen.theme = (chosen.theme || system) === 'dark' ? 'light' : 'dark';
  if (chosen.theme === system) localStorage.removeItem('djehuty-theme');
  else localStorage.setItem('djehuty-theme', chosen.theme);
  if (chosen.theme === system) chosen.theme = '';
};

// Copy buttons
const copyIcon = '<svg viewBox="0 0 16 16" aria-hidden="true"><rect x="5.5" y="5.5" width="8" height="8" rx="1.5"/><path d="M10.5 5.5V4A1.5 1.5 0 0 0 9 2.5H4A1.5 1.5 0 0 0 2.5 4v5A1.5 1.5 0 0 0 4 10.5h1.5"/></svg>';
const doneIcon = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="m3 8.5 3.5 3.5L13 4.5"/></svg>';
function addCopyButton(pre) {
  const block = document.createElement('div');
  const button = document.createElement('button');
  block.className = pre.className.replace('copy', 'block');
  button.type = 'button';
  button.ariaLabel = 'Copy';
  button.innerHTML = copyIcon;
  button.onclick = async () => {
    await navigator.clipboard.writeText(pre.textContent);
    button.innerHTML = doneIcon;
    button.className = 'done';
    setTimeout(() => { button.innerHTML = copyIcon; button.className = ''; }, 1500);
  };
  pre.replaceWith(block);
  block.append(pre, button);
}

// The list of pages on a small screen
const menu = $('.menu'), side = $('.side');
function toggleMenu(open) {
  side.classList.toggle('open', open);
  menu.ariaExpanded = open;
}
menu.onclick = () => toggleMenu(!side.classList.contains('open'));
// A link to a section stays on this page, so close the list too
side.onclick = event => { if (event.target.closest('a')) toggleMenu(false); };

// Mark the section on screen in the sidebar
let spots = [];
function markSection() {
  const passed = spots.filter(([, heading]) => heading.getBoundingClientRect().top < 140);
  const atEnd = innerHeight + scrollY >= document.body.scrollHeight - 4;
  const here = atEnd ? spots.at(-1) : passed.at(-1);
  for (const spot of spots) spot[0].classList.toggle('here', spot === here);
}
addEventListener('scroll', markSection, { passive: true });

// Runs for the first page and for each page you open after it
function setUpPage() {
  // Full addresses, so a link still works while the next page loads
  for (const link of document.querySelectorAll('.top a, .side a, main a')) link.href = link.href;
  document.querySelectorAll('pre.copy').forEach(addCopyButton);
  spots = [...document.querySelectorAll('.side ul ul a')].map(a => [a, document.getElementById(a.hash.slice(1))]);
  markSection();
  const current = $('[aria-current]', side), top = current.offsetTop - side.scrollTop;
  if (top < 0 || top > side.clientHeight - 80) side.scrollTop = current.offsetTop - side.clientHeight / 2;
}
setUpPage();

// Open pages without a reload. A browser without this API loads them the normal way.
const pages = new Map();
const isPage = url => url.startsWith(root) && url.split('#')[0].endsWith('/');

async function loadPage(url) {
  const answer = await fetch(url);
  if (!answer.ok) throw new Error(answer.status);
  return new DOMParser().parseFromString(await answer.text(), 'text/html');
}

function getPage(url) {
  url = url.split('#')[0];
  if (!pages.has(url)) {
    pages.set(url, loadPage(url));
    pages.get(url).catch(() => pages.delete(url));
  }
  return pages.get(url);
}

if (window.navigation) {
  navigation.addEventListener('navigate', event => {
    const { url } = event.destination;
    if (!event.canIntercept || event.hashChange || event.navigationType === 'reload' || !isPage(url)) return;
    event.intercept({
      async handler() {
        let page;
        try {
          page = await getPage(url);
        } catch {
          // Let the browser show what is wrong
          return location.reload();
        }
        if (event.signal.aborted) return;
        document.title = page.title;
        $('main').replaceWith(document.importNode($('main', page), true));
        side.innerHTML = $('.side', page).innerHTML;
        setUpPage();
      },
    });
  });
  // Get a page when the mouse or the keyboard reaches its link, so it opens at once
  for (const type of ['pointerover', 'focusin']) {
    addEventListener(type, event => {
      const link = event.target.closest?.('a');
      if (link && isPage(link.href)) getPage(link.href).catch(() => {});
    });
  }
}

// Search
const dialog = $('#search'), input = $('input', dialog), results = $('#results');
let entries, selected = 0;

async function openSearch() {
  if (dialog.open) return;
  dialog.showModal();
  input.select();
  if (!entries) {
    try {
      const answer = await fetch(root + 'search.json');
      if (!answer.ok) throw new Error(answer.status);
      entries = await answer.json();
    } catch {
      results.innerHTML = '<p>The search didn\'t load. Check your connection and open it again.</p>';
      return;
    }
  }
  showResults();
}

// 0 means the word isn't there. The start of a word counts more than its middle.
function weigh(text, word, weight) {
  const at = text.toLowerCase().indexOf(word);
  if (at < 0) return 0;
  return at === 0 || new RegExp('[^a-z0-9]' + escapeRegExp(word), 'i').test(text) ? weight : weight / 4;
}

function score(entry, words, whole) {
  let total = 0, missing = 0;
  for (const word of words) {
    const points = weigh(entry.title, word, 12) + weigh(entry.page, word, 4) + weigh(entry.text, word, 3);
    if (!points) missing++;
    total += points;
  }
  const title = entry.title.toLowerCase();
  if (title === whole) total += 40;
  else if (title.startsWith(whole)) total += 12;
  if (entry.kind === 'page' && title.includes(words[0])) total += 2;
  return { entry, total, missing };
}

function find(query) {
  const whole = query.trim().toLowerCase(), words = whole.split(/\s+/);
  if (!whole) return entries.filter(entry => entry.kind === 'page');
  const found = entries.map(entry => score(entry, words, whole)).filter(hit => hit.total && hit.missing < words.length);
  const full = found.filter(hit => !hit.missing);
  // No entry has all the words, so show the ones that have most of them
  return (full.length ? full : found)
    .sort((a, b) => a.missing - b.missing || b.total - a.total)
    .slice(0, 20)
    .map(hit => hit.entry);
}

function highlight(node, text, words) {
  const pattern = words.map(word => escapeRegExp(word)).join('|');
  if (!pattern) return node.append(text);
  text.split(new RegExp(`(${pattern})`, 'gi')).forEach((part, n) => {
    if (n % 2) node.append(Object.assign(document.createElement('mark'), { textContent: part }));
    else node.append(part);
  });
}

function snippet(text, words) {
  const at = Math.max(0, Math.min(...words.map(word => text.toLowerCase().indexOf(word)).filter(n => n >= 0), text.length));
  if (at === text.length || at < 70) return text.slice(0, 140) + (text.length > 140 ? '…' : '');
  const start = text.indexOf(' ', at - 50) + 1;
  return '…' + text.slice(start, start + 140) + (text.length > start + 140 ? '…' : '');
}

function showResults() {
  if (!entries) return;
  const query = input.value, words = query.toLowerCase().split(/\s+/).filter(Boolean);
  const found = find(query);
  results.replaceChildren(...found.map((entry, n) => {
    const row = document.createElement('a');
    row.href = root + entry.url;
    row.id = 'result' + n;
    row.role = 'option';
    row.tabIndex = -1;
    const name = document.createElement(entry.kind === 'row' ? 'code' : 'b');
    highlight(name, entry.title, words);
    const title = document.createElement('div');
    title.append(name);
    if (entry.page) title.append(' ', Object.assign(document.createElement('span'), { textContent: entry.page }));
    const text = document.createElement('small');
    highlight(text, snippet(entry.text, words), words);
    row.append(title, text);
    row.onmousemove = () => select(n);
    // A link to this same page only moves the scroll, so close the search too
    row.onclick = () => dialog.close();
    return row;
  }));
  if (!found.length) results.append(Object.assign(document.createElement('p'), { textContent: `Nothing found for "${query}". Try one word, like "menu" or "key".` }));
  results.scrollTop = 0;
  select(0);
}

function select(n) {
  const rows = results.querySelectorAll('a');
  if (!rows.length) return input.removeAttribute('aria-activedescendant');
  selected = (n + rows.length) % rows.length;
  rows.forEach((row, i) => { row.ariaSelected = i === selected; });
  input.setAttribute('aria-activedescendant', rows[selected].id);
}

input.addEventListener('input', showResults);
input.addEventListener('keydown', event => {
  if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
    select(selected + (event.key === 'ArrowDown' ? 1 : -1));
    $('[aria-selected=true]', results)?.scrollIntoView({ block: 'nearest' });
  } else if (event.key === 'Enter' && !event.isComposing) {
    $('[aria-selected=true]', results)?.click();
  } else {
    return;
  }
  event.preventDefault();
});

$('.find').onclick = openSearch;
$('.close', dialog).onclick = () => dialog.close();
dialog.addEventListener('click', event => { if (event.target === dialog) dialog.close(); });
addEventListener('keydown', event => {
  const typing = event.target.closest?.('input, textarea');
  const shortcut = (event.key === 'k' && (event.metaKey || event.ctrlKey)) || (event.key === '/' && !typing);
  if (!shortcut) return;
  event.preventDefault();
  openSearch();
});
