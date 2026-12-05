import './styles/tokens.css';
import './styles/base.css';
import './styles/shell.css';
import './styles/components.css';
import './styles/forms.css';
import './styles/views.css';
import './styles/print.css';

import { el } from './ui/dom.js';
import { applyTheme } from './ui/theme.js';
import { mountShell, onCreate } from './ui/shell.js';
import { route, overlay, startRouter, navigate, rerender, currentRoute } from './ui/router.js';
import { installShortcuts, onShortcut } from './ui/shortcuts.js';
import { topLayer } from './ui/dialog.js';
import { store } from './lib/store.js';
import { setMoneyDefaults } from './lib/money.js';
import { setBookTimeZone, setDateStyle } from './lib/dates.js';
import { runRecurring } from './lib/recurring-run.js';
import { renderHome } from './views/home.js';
import { clearViewStates, emptyState } from './views/page.js';
import { openTxn, openNew, openContactForm, openItemForm, openAccountForm } from './forms/lazy.js';

const root = document.getElementById('app');
let shell = null;

function applySettings() {
  setMoneyDefaults({ currency: store.settings.currency || 'USD' });
  setDateStyle(store.settings.dateStyle || 'mdy');
  setBookTimeZone(store.settings.timeZone);
  shell?.setCompany(store.settings.company?.name);
  document.title = `${store.settings.company?.name ? `${store.settings.company.name} - ` : ''}Accounting`;
}

// ---------------------------------------------------------------- routes

route('home', (main, r) => renderHome(main, r, { user }));

/**
 * Pages other than Home load on first visit, so opening the app downloads
 * and parses only what the first screen needs.
 */
function lazy(load, name) {
  let render = null;
  let loading = null;
  return (main, r) => {
    if (render) return render(main, r);
    if (!main.querySelector('.page-loading')) main.replaceChildren(el('div.page.page-loading', { 'aria-busy': 'true' }, el('div.skeleton', { style: { width: '220px', height: '30px', marginBottom: '24px' } }), el('div.skeleton', { style: { height: '300px' } })));
    loading ||= load().then((m) => {
      render = m[name];
      rerender();
      // Entering the page focused nothing (there was no heading yet): move
      // focus to the heading now, as for any other page, unless the user has
      // since moved on or put focus somewhere else.
      const at = document.activeElement;
      if (currentRoute() === r && !topLayer() && (!at || at === document.body || at.closest('nav'))) main.querySelector('h1')?.focus({ preventScroll: true });
    }).catch(() => {
      main.replaceChildren(el('div.page', {}, emptyState({ iconName: 'offline', title: 'This page could not be loaded', text: 'Check your connection and try again.', action: el('button.btn.btn-primary', { type: 'button', onclick: () => location.reload() }, 'Reload') })));
      loading = null;
    });
    return null;
  };
}
const txnList = () => import('./views/txnlist.js');
const contacts = () => import('./views/contacts.js');
const accounts = () => import('./views/accounts.js');
const reports = () => import('./views/reports.js');
const misc = () => import('./views/misc.js');
for (const name of ['sales', 'invoices', 'estimates', 'expenses', 'bills']) route(name, lazy(txnList, 'renderTxnList'));
route('customers', lazy(contacts, 'renderContacts'));
route('vendors', lazy(contacts, 'renderContacts'));
route('customer', lazy(contacts, 'renderContact'));
route('vendor', lazy(contacts, 'renderContact'));
route('items', lazy(() => import('./views/items.js'), 'renderItems'));
route('accounts', lazy(accounts, 'renderAccounts'));
route('register', lazy(accounts, 'renderRegister'));
route('banking', lazy(() => import('./views/banking.js'), 'renderBanking'));
route('rules', lazy(() => import('./views/rules.js'), 'renderRules'));
route('reconcile', lazy(() => import('./views/reconcile.js'), 'renderReconcile'));
route('reports', lazy(reports, 'renderReportList'));
route('report', lazy(reports, 'renderReport'));
route('household-budget', lazy(() => import('./views/budget.js'), 'renderBudget'));
route('recurring', lazy(misc, 'renderRecurring'));
route('sales-tax', lazy(misc, 'renderSalesTax'));
route('audit', lazy(misc, 'renderAudit'));
route('settings', lazy(() => import('./views/settings.js'), 'renderSettings'));
route('notfound', (main) => main.replaceChildren(el('div.page', {}, emptyState({ title: 'Page not found', text: 'That address does not match anything in your books.', action: el('a.btn.btn-primary', { href: '#/home' }, 'Go home') }))));
overlay('txn', ([id]) => openTxn(id));
overlay('new', ([type]) => openNew(type));

let lastRoute = null;
function renderPage(r, view, { refresh = false } = {}) {
  if (!shell) return;
  const main = shell.main;
  const samePage = lastRoute && lastRoute.path === r.path;
  const scroll = refresh || samePage ? main.scrollTop : 0;
  try {
    view(main, r);
  } catch (err) {
    console.error(err);
    main.replaceChildren(el('div.page', {}, emptyState({ iconName: 'warn', title: 'Something went wrong on this page', text: String(err.message || err), action: el('a.btn', { href: '#/home' }, 'Go home') })));
  }
  shell.highlight();
  if (refresh || samePage) {
    main.scrollTop = scroll;
  } else {
    main.scrollTop = 0;
    shell.closeMobilePanel();
    // Move focus to the new page's heading so screen readers announce it,
    // unless a form or dialog is open over the page.
    requestAnimationFrame(() => { if (!topLayer()) main.querySelector('h1')?.focus({ preventScroll: true }); });
  }
  lastRoute = r;
}

// ------------------------------------------------------------- creating

onCreate((target) => {
  if (target.startsWith('@')) {
    const what = target.slice(1);
    if (what === 'customer' || what === 'vendor') openContactForm({ kind: what });
    else if (what === 'item') openItemForm();
    else if (what === 'account') openAccountForm();
    else if (what === 'import') import('./views/banking.js').then((m) => m.openBankImport());
    else if (what === 'importCustomers') import('./views/importer.js').then((m) => m.openImport('customers'));
    else if (what === 'importVendors') import('./views/importer.js').then((m) => m.openImport('vendors'));
    else if (what === 'importItems') import('./views/importer.js').then((m) => m.openImport('items'));
    return;
  }
  openNew(target);
});

function wireShortcuts() {
  installShortcuts();
  onShortcut('newInvoice', () => openNew('invoice'));
  onShortcut('newPayment', () => openNew('payment'));
  onShortcut('newEstimate', () => openNew('estimate'));
  onShortcut('newExpense', () => openNew('expense'));
  onShortcut('newCheck', () => openNew('check'));
  onShortcut('newBill', () => openNew('bill'));
  onShortcut('newJournal', () => openNew('journal'));
  onShortcut('customers', () => navigate('customers'));
  onShortcut('vendors', () => navigate('vendors'));
  onShortcut('accounts', () => navigate('accounts'));
  onShortcut('items', () => navigate('items'));
  onShortcut('banking', () => navigate('banking'));
  onShortcut('reports', () => navigate('reports'));
  onShortcut('home', () => navigate('home'));
  onShortcut('search', () => shell?.focusSearch());
  onShortcut('help', () => document.dispatchEvent(new CustomEvent('shortcuts:help')));
}

// --------------------------------------------------------------- syncing

let refreshQueued = false;
function queueRefresh() {
  if (refreshQueued) return;
  refreshQueued = true;
  requestAnimationFrame(() => {
    refreshQueued = false;
    applySettings();
    // A form or dialog keeps its own state; the page underneath refreshes
    // when it closes.
    if (topLayer()) { pendingRefresh = true; return; }
    rerender();
  });
}
let pendingRefresh = false;
setInterval(() => { if (pendingRefresh && !topLayer()) { pendingRefresh = false; rerender(); } }, 400);

let user;
export function mountWorkspace(identity, bookTools) {
  user = {username:identity.displayName,uuid:identity.owner};
  applySettings();applyTheme(store.settings.theme || 'system');
  shell=mountShell(root,{user,picture:null,bookTools});
  applySettings();
  document.addEventListener('company:changed',applySettings);
  wireShortcuts();
  startRouter(renderPage);
  runRecurring(store);
}

export function refreshWorkspace() { queueRefresh(); }

export function switchWorkspace() {
  clearViewStates();
  lastRoute = null;
  applySettings();
  applyTheme(store.settings.theme || 'system');
  navigate('report/journal', {replace: true});
  runRecurring(store);
}
