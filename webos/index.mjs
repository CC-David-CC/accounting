import {mountBinaryStudio} from './binary-studio.mjs';
import manifest from './app.json' with {type:'json'};

async function undoStatement({files, path, acceptedRevision, dirty}, {book, statement, reason, requestId}) {
  const result = await files.request('undo-statement', {
    resource:'accounting', path, revision:acceptedRevision, dirty, book, statement, reason, requestId,
  });
  if (result.mode === 'local') return null;
  if (result.mode === 'save-first') throw Error('Save your edits before undoing a completed statement.');
  if (result.mode !== 'accepted' || !result.acceptedRevision) throw Error('Files did not confirm the statement change.');
  return result.acceptedRevision;
}

export function mount(host) {
  return mountBinaryStudio(host, {
    name:manifest.name, extension:manifest.extension, openExtensions:[manifest.extension],
    browserSession:true, scopedStorage:true, savedProjectCommand:undoStatement,
  });
}
