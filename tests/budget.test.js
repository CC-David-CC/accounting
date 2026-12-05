import { expect, it } from 'vitest';
import { budgetActivity } from '../src/lib/budget.js';
import { makeBooks } from './helpers/books.js';

it('compares a monthly plan with signed account activity and keeps unpaid bills on the accrual basis', () => {
  const { s, acct, vendor } = makeBooks();
  const checking = acct('Checking');
  const income = acct('Services');
  const utilities = acct('Utilities');
  const gifts = acct('Other Income');
  s.saveSettings({ monthlyBudgets: { '2026-12': [
    { account: income, amount: 20000 },
    { account: utilities, amount: 3500 },
    { account: gifts, amount: 0 },
  ] } });
  s.saveTxn({ type: 'deposit', date: '2026-12-02', accountId: checking, lines: [{ accountId: income, amount: 21000 }] });
  s.saveTxn({ type: 'deposit', date: '2027-01-01', accountId: checking, lines: [{ accountId: income, amount: 8000 }] });
  s.saveTxn({ type: 'bill', date: '2026-12-03', contactId: vendor.id, lines: [{ accountId: utilities, amount: 5000 }] });
  s.saveTxn({ type: 'expense', date: '2026-12-04', accountId: checking, lines: [{ accountId: acct('Meals'), amount: 2500 }] });

  const data = () => Object.fromEntries(budgetActivity(s, '2026-12')
    .map(row => [row.account.name, [row.planned, row.actual, row.favorable]]));
  expect(data()).toEqual({
    Services: [20000, 21000, 1000],
    Utilities: [3500, 5000, -1500],
    'Other Income': [0, 0, 0],
    Meals: [null, 2500, null],
  });
  expect(s.deleteAccount(gifts)).toBe('inactive');
  expect(data()['Other Income']).toEqual([0, 0, 0]);
});
