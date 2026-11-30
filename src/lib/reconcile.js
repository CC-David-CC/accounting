/**
 * Reconciliation: proving the books agree with a statement.
 *
 * A finished reconciliation stores the ids it cleared and the amount each had
 * on the account at that moment. "Reconciled" is derived from those records,
 * so finishing one never rewrites hundreds of transactions, and an edit made
 * afterwards shows up as a discrepancy instead of silently changing history.
 */
import { typeInfo } from './accounts.js';
import { isISODate } from './dates.js';

/** Amount a transaction moves an account (debit positive). */
export function amountOn(store, t, accountId) {
  let v = 0;
  for (const p of store.ledgerPostingsOf(t)) if (p.accountId === accountId) v += p.amount;
  return v;
}

export function lastReconciliation(store, accountId) {
  let last = null;
  for (const r of store.recons.values()) {
    if (r.accountId !== accountId || r.status !== 'done') continue;
    if (!last || r.statementDate > last.statementDate || (r.statementDate === last.statementDate && r.finishedAt > last.finishedAt)) last = r;
  }
  return last;
}

export function draftReconciliation(store, accountId) {
  for (const r of store.recons.values()) if (r.accountId === accountId && r.status === 'draft') return r;
  return null;
}

/** Sum of everything reconciled so far on the account (debit positive). */
export function beginningBalance(store, accountId) {
  // What each transaction was worth when it was reconciled, so a later edit
  // shows up as a discrepancy instead of quietly moving this number.
  let v = 0;
  const seen = new Set();
  for (const r of store.recons.values()) {
    if (r.accountId !== accountId || r.status !== 'done') continue;
    for (const id of r.clearedIds || []) {
      if (seen.has(id)) continue;
      seen.add(id);
      if (r.amounts && r.amounts[id] !== undefined) v += r.amounts[id];
      else {
        const t = store.txn(id);
        if (t) v += amountOn(store, t, accountId);
      }
    }
  }
  return v;
}

/** Unreconciled transactions on the account up to the statement date. */
export function candidates(store, accountId, statementDate) {
  const L = store.ledger('accrual');
  const idx = L.accountIndex.get(accountId);
  if (idx === undefined) return [];
  const reconciled = store.reconciledIds(accountId);
  const cleared = store.clearedIds(accountId);
  const by = new Map();
  const list = L.byAccount(idx);
  for (let k = 0; k < list.length; k++) {
    const i = list[k];
    const t = L.txns[L.txn[i]];
    if (reconciled.has(t.id)) continue;
    if (statementDate && t.date > statementDate) continue;
    if (!by.has(t.id)) by.set(t.id, { txn: t, amount: 0, cleared: cleared.has(t.id) });
    by.get(t.id).amount += L.amt[i];
  }
  return [...by.values()].filter((c) => c.amount !== 0).sort((a, b) => a.txn.date.localeCompare(b.txn.date));
}

/**
 * The numbers at the top of the reconcile screen, in the account's natural
 * sign (a card balance owed is positive).
 */
export function summarize(store, accountId, { endingBalance, selected, items }) {
  const sign = typeInfo(store.account(accountId)?.type).sign;
  const begin = beginningBalance(store, accountId);
  let increases = 0; let decreases = 0; let nIn = 0; let nOut = 0;
  for (const c of items) {
    if (!selected.has(c.txn.id)) continue;
    const natural = c.amount * sign;
    if (natural >= 0) { increases += natural; nIn++; } else { decreases += -natural; nOut++; }
  }
  const beginning = begin * sign;
  const cleared = beginning + increases - decreases;
  return { beginning, increases, decreases, nIn, nOut, cleared, ending: endingBalance, difference: Math.round(endingBalance - cleared) };
}

/** Record a finished reconciliation. Returns the record to save. */
export function finishRecord(store, { accountId, statementDate, endingBalance, selected, draftId = null, adjustmentId = null }) {
  assertStatement(store, accountId, statementDate, endingBalance);
  const items = candidates(store, accountId, statementDate);
  const valid = items.filter(({txn}) => selected.has(txn.id));
  if (valid.length !== selected.size || summarize(store, accountId, {endingBalance, selected, items}).difference !== 0) {
    throw Error('The selected entries do not match the statement ending balance.');
  }
  const amounts = Object.fromEntries(valid.map(({txn, amount}) => [txn.id, amount]));
  const sign = typeInfo(store.account(accountId)?.type).sign;
  return {
    id: draftId || undefined,
    accountId,
    statementDate,
    endingBalance,
    beginningBalance: beginningBalance(store, accountId) * sign,
    clearedIds: [...selected],
    amounts,
    adjustmentId,
    status: 'done',
    finishedAt: Date.now(),
  };
}

export function assertStatement(store, accountId, date, ending) {
  if (!['bank', 'creditCard'].includes(store.account(accountId)?.type) || !isISODate(date)
    || !Number.isSafeInteger(ending)) throw Error('Choose a bank account and enter a valid statement date and balance.');
  if (date <= (lastReconciliation(store, accountId)?.statementDate || '')) {
    throw Error('The statement date must follow the last completed reconciliation.');
  }
}

export function validateReconciliations(store) {
  const statements = [...store.recons.values()].sort((a, b) => String(a.statementDate).localeCompare(String(b.statementDate)));
  const books = new Map();
  for (const record of statements) {
    const {accountId, statementDate, endingBalance, clearedIds} = record;
    const account = store.account(accountId);
    if (!['bank', 'creditCard'].includes(account?.type) || !isISODate(statementDate)
      || !Number.isSafeInteger(endingBalance) || !Array.isArray(clearedIds)
      || new Set(clearedIds).size !== clearedIds.length || clearedIds.some((id) => typeof id !== 'string' || !id)
      || !['draft', 'done'].includes(record.status)) throw Error('Invalid bank reconciliation.');
    if (record.status !== 'done') continue;
    const state = books.get(accountId) || {date: '', balance: 0, cleared: new Set()};
    const amounts = record.amounts;
    if (statementDate <= state.date || record.beginningBalance !== state.balance || !amounts
      || Object.keys(amounts).length !== clearedIds.length || clearedIds.some((id) => state.cleared.has(id)
        || !Number.isSafeInteger(amounts[id]) || !amounts[id]) || (record.adjustmentId && !clearedIds.includes(record.adjustmentId))) {
      throw Error('Invalid bank reconciliation history.');
    }
    const movement = clearedIds.reduce((total, id) => total + amounts[id], 0) * typeInfo(account.type).sign;
    if (!Number.isSafeInteger(movement) || state.balance + movement !== endingBalance) {
      throw Error('Invalid bank reconciliation ending balance.');
    }
    clearedIds.forEach((id) => state.cleared.add(id));
    books.set(accountId, {date: statementDate, balance: endingBalance, cleared: state.cleared});
  }
}

/** Undo the most recent reconciliation of an account (back to unreconciled). */
export function undoLast(store, accountId) {
  const last = lastReconciliation(store, accountId);
  if (!last) return null;
  store.remove('recons', last.id);
  return last;
}
