import {readFileSync} from 'node:fs';
import {describe, expect, it} from 'vitest';
import {postings, TXN_TYPES} from '../src/lib/txn.js';

const fixture = JSON.parse(readFileSync(new URL('../server/tests/statement-postings.json', import.meta.url), 'utf8'));
const context = {
  role: name => fixture.roles[name],
  item: id => fixture.items.find(item => item.id === id),
  taxRate: id => fixture.taxRates.find(rate => rate.id === id),
};

describe('bank statement source documents', () => {
  it('covers every native transaction type', () => {
    expect(new Set(fixture.cases.map(row => row.transaction.type))).toEqual(new Set(Object.keys(TXN_TYPES)));
  });
  for (const {transaction, expected} of fixture.cases) {
    it(transaction.type + (transaction.voided ? ' (void)' : ''), () => {
      const accounts = new Map();
      for (const {accountId, amount} of postings(transaction, 'accrual', context)) {
        accounts.set(accountId, (accounts.get(accountId) || 0) + amount);
      }
      expect(Object.fromEntries([...accounts].filter(([,amount]) => amount !== 0))).toEqual(expected);
    });
  }
});
