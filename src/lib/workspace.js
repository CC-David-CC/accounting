const files=new Map();
export function loadDocuments(blobs){files.clear();for(const [path,blob] of blobs) files.set(path,blob);}
export const documents={
  async read(path){if(!files.has(path))throw Error('Missing journal attachment.');return files.get(path);},
  async write(path,blob){
    const slash=path.lastIndexOf('/'),dir=path.slice(0,slash+1),name=path.slice(slash+1);
    let filename=name;
    for(let n=2;files.has(dir+filename);n++) filename=n+'-'+name;
    files.set(dir+filename,blob);return {path:dir+filename,name:filename};
  },
  async delete(path){files.delete(path);}
};
