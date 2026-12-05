import { typeInfo } from './accounts.js';
import { endOfMonth } from './dates.js';

export function budgetAccount(account) {
  return typeInfo(account.type).cls === 'income' || typeInfo(account.type).cls === 'expense';
}

export function budgetPlan(book, month) {
  const stored = book.settings.monthlyBudgets?.[month];
  if (!Array.isArray(stored)) return new Map();
  return new Map(stored.filter(row => row && typeof row.account === 'string' &&
    Number.isSafeInteger(row.amount) && row.amount >= 0).map(row => [row.account, row.amount]));
}

export function budgetActivity(book, month) {
  const from = month + '-01';
  const ledger = book.ledger('accrual');
  const actuals = ledger.activity(from, endOfMonth(from));
  const plan = budgetPlan(book, month);
  const rows = [];
  for (const { account } of book.chart({ includeInactive: true })) {
    if (!budgetAccount(account)) continue;
    const { cls, sign } = typeInfo(account.type);
    const planned = plan.get(account.id) ?? null;
    const actual = (actuals[ledger.accountIndex.get(account.id)] ?? 0) * sign || 0;
    if (planned === null && actual === 0) continue;
    const favorable = planned === null ? null : (actual - planned) * -sign || 0;
    rows.push({ account, cls, planned, actual, favorable });
  }
  return rows;
}
