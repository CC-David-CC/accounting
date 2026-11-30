if (window.frameElement?.runSavedProjectCommand) {
  window.undoSavedStatement = values => window.frameElement.runSavedProjectCommand(values);
}
window.mountFramedJsonProject({app:'accounting',version:1,url:'./native.html'});
