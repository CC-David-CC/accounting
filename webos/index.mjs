import {createAppProjectStore, mountBinaryStudio} from './binary-studio.mjs';
import {installBusinessBooks} from './business-books.mjs';
import {installTownBudgets} from './public-budget.mjs';
import manifest from './app.json' with {type:'json'};

const projectStore = createAppProjectStore({resource:'accounting', name:manifest.name, maxBytes:32 * 1024 * 1024});

async function undoStatement({files, path, project, acceptedRevision, dirty}, {book, statement, reason, requestId}) {
  const result = await files.request(project ? 'undo-app-statement' : 'undo-statement', {
    resource:'accounting', ...(project ? {project} : {path}),
    revision:acceptedRevision, dirty, book, statement, reason, requestId,
  });
  if (result.mode === 'local') return null;
  if (result.mode === 'save-first') throw Error('Save your edits before undoing a completed statement.');
  if (result.mode !== 'accepted' || !result.acceptedRevision) throw Error('Accounting did not confirm the statement change.');
  return result.acceptedRevision;
}

export function mount(host) {
  const studio = mountBinaryStudio(host, {
    name:manifest.name, extension:manifest.extension, openExtensions:[manifest.extension],
    browserSession:true, scopedStorage:true, projectStore, branchApp:manifest.id, savedProjectCommand:undoStatement,
  });
  installTownBudgets(studio,host);
  return installBusinessBooks(studio,host,'accounting');
}
