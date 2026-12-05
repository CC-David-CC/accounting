import { el, swap } from '../ui/dom.js';
import { pageHead, viewState } from './page.js';
import { toastError } from '../ui/toast.js';
import { today } from '../lib/dates.js';
import { budgetAccount, budgetActivity, budgetPlan } from '../lib/budget.js';
import { centsToInput, formatMoney, parseMoney } from '../lib/money.js';
import { store } from '../lib/store.js';

export function renderBudget(main) {
  const view = viewState('household-budget', { month: today(undefined, store.settings.timeZone).slice(0, 7) });
  const currency = store.settings.currency;
  const planned = budgetPlan(store, view.month);
  const format = value => value === null ? '—' : formatMoney(value, { currency });
  const rerender = () => renderBudget(main);
  const month = el('input.input', { type: 'month', value: view.month, min: '0001-01', max: '9999-12',
    'aria-label': 'Budget month', onchange: event => {
      const field = event.currentTarget;
      if (!field.value || !field.validity.valid) { field.value = view.month; return; }
      view.month = field.value;
      rerender();
    } });
  const rows = budgetActivity(store, view.month);
  const report = el('section.report-sheet', {},
    el('div.report-header', {}, el('div.report-company', {}, store.settings.company.name),
      el('div.report-basis', {}, currency + ' · Accrual')),
    rows.length ? el('div.report-scroll', {}, el('table.report-table', { 'aria-label': 'Monthly budget comparison' },
      el('thead', {}, el('tr', {}, ['Account', 'Planned', 'Actual', 'Favorable variance'].map(title => el('th', { scope: 'col' }, title)))),
      el('tbody', {}, rows.map(row => el('tr', {},
        el('th', { scope: 'row' }, row.account.name),
        el('td', {}, format(row.planned)), el('td', {}, format(row.actual)), el('td', {}, format(row.favorable)))))))
      : el('p.muted', {}, 'No planned or posted amounts for this month.'));

  const controls = el('div.report-controls', {},
    el('label.field', {}, el('span.field-label', {}, 'Budget month'), month));
  if (!store.readOnly) {
    const amount = el('input.input', { type: 'text', inputMode: 'decimal', maxLength: 18, 'aria-label': 'Planned amount' });
    const remove = el('button.btn', { type: 'button', disabled: true, onclick: () => {
      planned.delete(account.value);
      savePlan();
    } }, 'Remove planned amount');
    const account = el('select.input', { 'aria-label': 'Budget account', onchange: () => {
      const existing = planned.get(account.value);
      amount.value = existing === undefined ? '' : centsToInput(existing);
      remove.disabled = existing === undefined;
    } }, el('option', { value: '' }, 'Choose an account'),
    store.chart({ includeInactive: true }).filter(({ account }) => budgetAccount(account) && (account.active !== false || planned.has(account.id)))
      .map(({ account }) => el('option', { value: account.id }, account.name)));
    function savePlan() {
      store.saveSettings({ monthlyBudgets: { [view.month]: Array.from(planned, ([account, amount]) => ({ account, amount })) } });
      rerender();
    }
    const form = el('form.report-controls', { onsubmit: event => {
      event.preventDefault();
      const literal = amount.value.trim();
      if (!account.value || !/^(?:\d+(?:[.,]\d{1,2})?|[.,]\d{1,2})$/.test(literal)) {
        toastError('Choose an account and enter a non-negative amount with up to two decimal places.');
        return;
      }
      const cents = parseMoney(literal);
      if (!Number.isSafeInteger(cents)) { toastError('Enter a smaller planned amount.'); return; }
      planned.set(account.value, cents);
      savePlan();
    } },
    el('label.field', {}, el('span.field-label', {}, 'Budget account'), account),
    el('label.field', {}, el('span.field-label', {}, 'Planned amount in ' + currency), amount),
    el('button.btn.btn-primary', { type: 'submit' }, 'Save planned amount'), remove);
    report.prepend(form);
  }
  swap(main, el('div.page.wide', {}, pageHead({ title: 'Household budget', crumbs: [['Reports', 'reports'], ['Household budget']] }),
    controls, report));
}
