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
  if (host.session().public.kind==='registered') {
    const controller = new AbortController(), dispose = studio.dispose;
    studio.dispose = () => { controller.abort(); dispose(); };
    studio.ready.then(async () => {
      const context = await host.storage.workspaceFileContext();
      if (!context.valid() || controller.signal.aborted) return;
      const {installProcurementTenders} = await import('./procurement-tenders.mjs');
      installProcurementTenders(studio,context,controller.signal,manifest.id);
      const {installConsignments} = await import('./consignments.mjs');
      installConsignments(studio,context,controller.signal,manifest.id);
      const {installSharedServices} = await import('./shared-services.mjs');
      installSharedServices(studio,context,controller.signal,manifest.id);
      const {installInKindSettlements} = await import('./in-kind-settlements.mjs');
      installInKindSettlements(studio,context,controller.signal,manifest.id);
      const {installPurchasingAgents} = await import('./purchasing-agents.mjs');
      installPurchasingAgents(studio,context,controller.signal,manifest.id);
      const {installConcessionRoyalties} = await import('./concession-royalties.mjs');
      installConcessionRoyalties(studio,context,controller.signal,manifest.id);
      const {installJointVentures} = await import('./joint-ventures.mjs');
      installJointVentures(studio,context,controller.signal,manifest.id);
      const {installCargoClaims} = await import('./cargo-claims.mjs');
      installCargoClaims(studio,context,controller.signal,manifest.id);
      const {installVendorBillReview} = await import('./vendor-bill-review.mjs');
      installVendorBillReview(studio,context,controller.signal,manifest.id);
      const {installBeneficiaryCustody} = await import('./beneficiary-custody.mjs');
      installBeneficiaryCustody(studio,context,controller.signal,manifest.id);
      const {installCommercialLoans} = await import('./commercial-loans.mjs');
      installCommercialLoans(studio,context,controller.signal,manifest.id);
      const {installOutsideExchange} = await import('./outside-exchange.mjs');
      installOutsideExchange(studio,context,controller.signal,manifest.id);
      const {installRestrictedGrants} = await import('./restricted-grants.mjs');
      installRestrictedGrants(studio,context,controller.signal,manifest.id);
      const {installIntercompanyReports} = await import('./intercompany-reports.mjs');
      installIntercompanyReports(studio,context,controller.signal);
      const {installCashForecast} = await import('./cash-forecast.mjs');
      installCashForecast(studio,context,controller.signal);
      const {installRegionalConsolidation} = await import('./regional-consolidation.mjs');
      installRegionalConsolidation(studio,context,controller.signal);
      const {installOwnerPackets} = await import('./owner-packets.mjs');
      installOwnerPackets(studio,context,controller.signal);
      const {installRefundCases}=await import('./refund-cases.mjs');
      installRefundCases(studio,context,controller.signal,'accounting');
      const {installTeamProjects} = await import('./team-projects.mjs');
      await installTeamProjects(studio,context,controller.signal,manifest);
    }).catch(error => {
      if (!controller.signal.aborted && ![403,404].includes(error.status))
        console.warn('Procurement tenders unavailable.',error.message);
    });
  }
  return installBusinessBooks(studio,host,'accounting');
}
