# Accounting on WebOS

Source comes from src/accounting and the root MIT license in HeyPuter/everything at 4942b165249ac1bec4109063cee242824877309e. Run npm ci, npm test -- --maxWorkers=2 --testTimeout=30000 and npm run build. The local source includes the lock and third-party notices.

The .accountingbook file holds the native puter-bookkeeping-backup and all referenced transaction attachments. A new project starts with an empty company and chart of accounts. Location books inside the project each own a chart, journal, home currency, calendar and attachment workspace. Currency is fixed once activity exists. The native store owns bookkeeping, report generation, integer-cent postings, reconciliation, recurring entries and journal validation. File import also checks account references, unique identities, balanced journal amounts, statement arithmetic, linked journal reversals, and attachment ownership and bytes. The host mountFramedJsonProject isolates each document. webos/index.mjs delegates owner scope, revision acceptance, dirty tracking and guest lifetime to Desktop and Files. Email delivery, shared books, cloud synchronization and live banking are separate service candidates. Invoicing, Expenses and POS each retain their own operational records.

## Physical phone replay

1. In Office → Accounting, tap Create → Journal entry. Choose Checking and Opening Balances on separate lines. Enter 125.00 as a debit and 125.00 as a credit, add a description and test attachment, and save and close.
2. Use Location books to name the primary book and add a Tokyo book with its own time zone and currency. Check both totals in Journal. Save as Review.accountingbook. After a fresh sign-in reopen from My files and check both totals, open the entry and verify the attachment. Finish a Checking statement using the same ending balance. Reopen the original entry and use More to post a dated correction, then reverse the correction. Check the Checking register, trial balance, and unchanged statement history.
3. With a balanced edit pending, try Save as at a separate occupied name. Verify the remote file and the local edit survive, then save and reopen the original.
4. In Anon create and reopen a different balanced journal in the temporary Files. Verify a fresh guest cannot see the prior guest file or the owner's book.
