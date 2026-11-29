import {mountWorkspace} from '../src/main.js';
import {store,COLLECTIONS} from '../src/lib/store.js';
import {validateBackup,exportBackup} from '../src/lib/backup.js';
import {validateTxn} from '../src/lib/txn.js';
import {documents,loadDocuments} from '../src/lib/workspace.js';

function inspect(backup){
  validateBackup(backup);
  const refs=[],records=new Map([['settings',backup.settings]]),c=backup.collections;
  for(const [name,prefix] of Object.entries(COLLECTIONS)){
    if(!Array.isArray(c[name]))throw Error('Missing accounting collection.');
    for(const record of c[name]){
      const key=prefix+':'+record.id;if(records.has(key))throw Error('Duplicate accounting record.');
      records.set(key,record);
    }
  }
  for(const t of c.txns){
    if(t.type==='journal'&&!t.voided){
      if(validateTxn(t).length||t.lines.some(l=>!records.has('a:'+l.accountId)))throw Error('Invalid journal posting.');
    }
    for(const a of t.attachments||[]){
      if(!a?.name||/[\\/]/.test(a.name)||['.','..'].includes(a.name)||a.path!=='attachments/'+t.id+'/'+a.name)throw Error('Invalid journal attachment.');
      refs.push(a);
    }
  }
  return {records,refs};
}
window.prepareWebOSProject=async(doc,identity,codec)=>{
  if(doc){
    const {records,refs}=inspect(doc.backup);
    loadDocuments(codec.unpack(refs,doc.files));store.loadRecords(records);
    if(store.stats().imbalance!==0)throw Error('Invalid unbalanced ledger.');
  }else store.createCompany({name:'My Company'});
  return {activate(change){history.replaceState(null,'',location.pathname+'#/report/journal');mountWorkspace(identity,change);},
    async snapshot(){const backup=structuredClone(exportBackup(store)),{refs}=inspect(backup);return {backup,files:await codec.pack(refs,p=>documents.read(p))};}};
};
