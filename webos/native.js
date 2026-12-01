import {mountWorkspace, refreshWorkspace, switchWorkspace} from '../src/main.js';
import {Store, useStore, COLLECTIONS} from '../src/lib/store.js';
import {validateBackup,exportBackup} from '../src/lib/backup.js';
import {validateTxn} from '../src/lib/txn.js';
import {documentWorkspace, useDocumentWorkspace} from '../src/lib/workspace.js';
import {bookProfile, projectBooks} from '../src/lib/locations.js';
import {validateReconciliations} from '../src/lib/reconcile.js';
import {bookTools} from '../src/ui/books.js';
import {isISODate} from '../src/lib/dates.js';

function inspect(backup){
  validateBackup(backup);
  if (!/^[A-Z]{3}$/.test(backup.settings?.currency ?? 'USD')) throw Error('Invalid book currency.');
  const refs=[],records=new Map([['settings',backup.settings]]),c=backup.collections;
  for(const [name,prefix] of Object.entries(COLLECTIONS)){
    if(!Array.isArray(c[name]))throw Error('Missing accounting collection.');
    for(const record of c[name]){
      const key=prefix+':'+record.id;if(records.has(key))throw Error('Duplicate accounting record.');
      records.set(key,record);
    }
  }
  for(const t of c.txns){
    if (!isISODate(t.date)) throw Error('Invalid transaction date.');
    if(t.type==='journal'&&!t.voided){
      if (validateTxn(t).length || t.lines.some((line) => !records.has('a:' + line.accountId)
        || ![line.debit ?? 0, line.credit ?? 0].every((amount) => Number.isSafeInteger(amount) && amount >= 0))) {
        throw Error('Invalid journal posting.');
      }
    }
    for(const a of t.attachments||[]){
      if(!a?.name||/[\\/]/.test(a.name)||['.','..'].includes(a.name)||a.path!=='attachments/'+t.id+'/'+a.name)throw Error('Invalid journal attachment.');
      refs.push(a);
    }
  }
  return {records,refs};
}

function validateBook(store) {
  if (store.stats().imbalance !== 0) throw Error('Invalid unbalanced ledger.');
  validateReconciliations(store);
  const links = new Map();
  for (const entry of store.txns.values()) {
    if (!entry.correctionOf && !entry.reversalOf) continue;
    store.assertJournalLink(entry, {archived: true});
    links.set(entry.id, entry.correctionOf || entry.reversalOf);
  }
  for (const id of links.keys()) {
    const seen = new Set();
    for (let link = id; links.has(link); link = links.get(link)) {
      if (seen.has(link)) throw Error('Cyclic linked journal history.');
      seen.add(link);
    }
  }
}

function openBook(profile, document, codec, currency = 'USD') {
  const store = new Store();
  let blobs = [];
  if (document) {
    const {records, refs} = inspect(document.backup);
    blobs = codec.unpack(refs, document.files);
    store.loadRecords(records);
    validateBook(store);
  } else {
    store.createCompany({name: profile?.name || 'My Company', currency});
    if (profile) store.saveSettings({timeZone: profile.timeZone});
  }
  const exportedAt = document ? document.backup.exportedAt : new Date().toISOString();
  return {profile, store, exportedAt, workspace: documentWorkspace(blobs)};
}

window.prepareWebOSProject = async (doc, identity, codec) => {
  const books = projectBooks(doc).map(({profile, document}) => openBook(profile, document, codec));
  let active, change;
  if (window.parent.undoSavedStatement) {
    let pending;
    window.undoSavedStatement = async (statement, reason) => {
      const book = active.profile?.id ?? '@primary';
      if (!pending || pending.book !== book || pending.statement !== statement || pending.reason !== reason) {
        pending = {book, statement, reason, requestId:crypto.randomUUID()};
      }
      const handled = await window.parent.undoSavedStatement(pending);
      pending = null;
      return handled;
    };
  }
  const listen = (book) => book.store.on(() => { change(); if (book === active) refreshWorkspace(); });
  function show(book) {
    active = book;
    useStore(book.store);
    useDocumentWorkspace(book.workspace);
  }
  function save(existing, {name, zone, currency}) {
    const profile = bookProfile(name, existing?.profile?.timeZone ?? zone, existing?.profile?.id);
    if (books.some((book) => book !== existing && book.profile?.name.toLowerCase() === profile.name.toLowerCase())) {
      throw Error('A location with that name already exists.');
    }
    if (!existing) {
      const book = openBook(profile, null, codec, currency);
      books.push(book);
      listen(book);
      change();
      return book;
    }
    existing.store.saveSettings({timeZone: profile.timeZone, currency});
    existing.profile = profile;
    return existing;
  }
  return {
    activate(dirty) {
      change = dirty;
      books.forEach(listen);
      show(books[0]);
      history.replaceState(null, '', location.pathname + '#/report/journal');
      mountWorkspace(identity, bookTools({list: () => books, current: () => active, select: (book) => {
        show(book);
        switchWorkspace();
      }, save}));
    },
    async snapshot() {
      const [primary, ...extra] = await Promise.all(books.map(async ({profile, store, exportedAt, workspace}) => {
        validateBook(store);
        const backup = structuredClone(exportBackup(store, exportedAt));
        if (exportedAt === undefined) delete backup.exportedAt;
        const {refs} = inspect(backup);
        const files = await codec.pack(refs, (path) => workspace.read(path));
        return {profile, document: {backup, files}};
      }));
      return {...primary.document, ...(primary.profile ? {location: primary.profile} : {}), ...(extra.length ? {books: extra} : {})};
    },
  };
};
