import {townAccountsSummary} from './town-accounts-summary.mjs';

function element(tag, caption) {
  const node = document.createElement(tag);
  if (caption !== undefined) node.textContent = caption;
  return node;
}

function field(caption, input) {
  const row = element('div');
  row.className = 'town-budget-field';
  const label = element('label', caption);
  input.id = 'town-budget-' + crypto.randomUUID();
  label.htmlFor = input.id;
  row.append(label, input);
  return row;
}

function input(max, type = 'text', required = true) {
  const node = element('input');
  node.type = type;
  node.maxLength = max;
  node.required = required;
  return node;
}

function choices(items, placeholder = 'Choose an option', required = true) {
  const node = element('select');
  node.add(new Option(placeholder, ''));
  for (const item of items) node.add(new Option(item.name, item.id));
  if (required && items.length === 1) node.value = items[0].id;
  node.required = required;
  return node;
}

const byTitle = row => ({id:row.id, name:row.title});
const integers = new Intl.NumberFormat();
function amount(raw, currency) {
  const value = BigInt(raw);
  if (currency === 'CC') return integers.format(value) + ' CC';
  const digits = value < 0n ? -value : value;
  const sign = value < 0n ? '−' : '';
  return `${currency} ${sign}${integers.format(digits / 100n)}.${String(digits % 100n).padStart(2, '0')}`;
}

function units(raw, currency) {
  const value = /^(\d+)(?:\.(\d{1,2}))?$/.exec(raw.trim());
  if (!value || (currency === 'CC' && value[2])) throw Error(currency === 'CC'
    ? 'Enter a whole CC amount.' : 'Enter an amount with up to two decimal places.');
  const number = Number(currency === 'CC' ? BigInt(value[1]) : BigInt(value[1])*100n + BigInt((value[2] ?? '').padEnd(2, '0')));
  if (!Number.isSafeInteger(number) || number <= 0) throw Error('Enter a positive amount within range.');
  return number;
}

function figures(rows, currency) {
  const list = element('dl');
  for (const [name, value] of rows) list.append(element('dt', name), element('dd', amount(value, currency)));
  return list;
}

export function installTownBudgets(studio, host) {
  if (host.session().public.kind !== 'registered') return studio;
  const controller = new AbortController();
  const {signal} = controller;
  const dispose = studio.dispose;
  studio.dispose = () => { controller.abort(); dispose(); };
  const title = 'Town budgets';
  const launcher = element('button', title);
  launcher.type = 'button';
  studio.element.querySelector('.binary-studio-tools').append(launcher);
  launcher.addEventListener('click', open, {signal});
  return studio;

  function open() {
    if (studio.element.querySelector('dialog[open]')) return;
    const dialog = element('dialog');
    dialog.className = 'binary-studio-town-budget';
    dialog.setAttribute('aria-label', title);
    const content = element('section');
    const feedback = element('p');
    feedback.setAttribute('role', 'status');
    const header = element('header');
    const heading = element('div');
    const close = element('button', 'Close');
    close.type = 'button';
    const dismiss = () => dialog.close();
    close.onclick = dismiss;
    heading.append(element('h2', title), close);
    header.append(heading, feedback);
    dialog.append(header, content);
    studio.element.append(dialog);
    dialog.showModal();
    signal.addEventListener('abort', dismiss, {once:true});
    dialog.addEventListener('close', () => {
      signal.removeEventListener('abort', dismiss);
      dialog.remove();
      if (!signal.aborted) launcher.focus();
    }, {once:true});

    const transactions = new Map();
    let context;
    function active() {
      if (!dialog.open || signal.aborted || !context.valid()) throw new DOMException('Account session ended.', 'AbortError');
    }
    async function send(operation, fields = {}, receipt = null, reportState = null) {
      active();
      if (receipt) {
        const key = JSON.stringify([operation, fields, reportState]);
        if (!transactions.has(key)) transactions.set(key, crypto.randomUUID());
        fields = {...fields, [receipt]:transactions.get(key)};
      }
      const result = await context.files.request('budget-' + operation, {resource:'accounting', ...fields});
      active();
      return result;
    }

    async function run(action) {
      if (!dialog.open || content.inert) return;
      content.inert = true;
      feedback.textContent = '';
      try { feedback.textContent = await action() ?? ''; }
      catch (error) { if (dialog.open && error.name !== 'AbortError') feedback.textContent = error.message; }
      finally { content.inert = false; }
    }
    function button(caption, action) {
      const node = element('button', caption);
      node.type = 'button';
      node.onclick = () => void run(action);
      return node;
    }
    function form(caption, children, action) {
      const node = element('form');
      const submit = element('button', caption);
      submit.type = 'submit';
      node.append(...children, submit);
      node.onsubmit = event => {
        event.preventDefault();
        void run(action);
      };
      return node;
    }
    function panel(heading, ...children) {
      const article = element('article');
      article.append(element('h3', heading), ...children);
      return article;
    }
    function back(target) {
      return button('Back to budget', () => show(target));
    }

    async function list() {
      const {towns, budgets} = await send('list');
      content.replaceChildren();
      for (const budget of budgets) content.append(panel(budget.title,
        element('p', `${budget.town} · ${budget.starts} to ${budget.ends} · ${budget.adopted ? 'Adopted' : 'Draft'}`),
        button('Open budget', () => show(budget.id))));
      if (towns.length) content.append(button('Prepare a budget', () => start(towns)));
      if (!towns.length && !budgets.length) content.append(element('p', 'No town budgets are shared with you.'));
    }

    function start(towns) {
      const saved = studio.inspect();
      if (!saved.project || !saved.acceptedRevision || saved.dirty) throw Error('Open a saved Accounting project for the town.');
      const team = choices(towns);
      const name = input(120);
      const starts = input(10, 'date');
      const ends = input(10, 'date');
      content.replaceChildren(button('Back to town budgets', list), form('Create town budget', [field('Town', team),
        field('Budget title', name), field('Fiscal period starts', starts), field('Fiscal period ends', ends)], async () => {
        const created = await send('start', {team:team.value, item:saved.project, expected:saved.acceptedRevision,
          title:name.value.trim(), starts:starts.value, ends:ends.value}, 'target');
        await show(created.id);
        return 'Town budget created.';
      }));
    }

    async function contractProjects(doc) {
      const projects = [];
      let after = null;
      do {
        const page = await context.files.request('project-list',{resource:'contracts', after});
        active();
        projects.push(...page.projects);
        after = page.next;
      } while (after);
      const project = choices(projects.map(byTitle));
      content.replaceChildren(back(doc.id));
      if (!projects.length) content.append(element('p', 'Save a Contracts project containing active agreements for this fiscal period.'));
      else content.append(form('Choose an agreement', [field('Contracts project', project)], () =>
        registerContract(doc, projects.find(row => row.id === project.value))));
    }

    async function registerContract(doc, project) {
      const source = {target:doc.id, item:project.id, expected:project.acceptedRevision};
      const available = await send('contract-options', source);
      content.replaceChildren(back(doc.id));
      if (!available.length) {
        content.append(element('p', 'This revision has no priced, active contracts in the fiscal period.'));
        return;
      }
      const option = choices(available.map(item => ({id:item.id, name:`${item.title} · ${item.amount} ${item.currency ?? ''}`})));
      const scope = choices(doc.departments);
      const kind = choices([{id:'work', name:'Work agreement'}, {id:'grant', name:'Restricted grant'}]);
      content.append(form('Register agreement', [field('Agreement', option), field('Department', scope), field('Agreement type', kind)], async () => {
        await send('add-contract', {...source, scope:scope.value, contractKey:option.value, kind:kind.value}, 'record');
        await show(doc.id);
        return 'The accepted agreement revision is linked.';
      }));
    }

    async function appropriation(doc) {
      const books = await send('accounts', {target:doc.id});
      const scope = choices(doc.departments);
      const caption = input(120);
      const allocation = input(22);
      allocation.inputMode = 'decimal';
      const book = choices([{id:'CC', name:'Town wallet · CC'}, ...books.map(row => ({id:row.id, name:`${row.name} · ${row.currency}`}))]);
      const details = element('section');
      let currency, expense, cash, grant, restriction, eligible;
      function update() {
        const selected = books.find(row => row.id === book.value);
        currency = book.value === 'CC' ? 'CC' : selected?.currency;
        const options = doc.contracts.filter(row => row.scope === scope.value && row.currency === currency);
        grant = choices(options.filter(row => row.kind === 'grant').map(byTitle), 'General appropriation', false);
        eligible = choices(options.filter(row => row.kind === 'work').map(byTitle));
        eligible.remove(0);
        eligible.multiple = true;
        eligible.size = Math.min(5, Math.max(2, eligible.options.length));
        const accounts = selected?.accounts ?? [];
        expense = choices(accounts.filter(row => row.type === 'expense'));
        cash = choices(accounts.filter(row => row.type === 'bank'));
        restriction = choices(accounts.filter(row => row.type === 'otherCurrentLiability'));
        details.replaceChildren();
        if (selected) details.append(field('Expense account', expense), field('Cash account', cash));
        const restrictions = element('section');
        function updateGrant() {
          restrictions.replaceChildren();
          if (!grant.value) return;
          if (selected) restrictions.append(field('Restricted funds liability', restriction));
          restrictions.append(field('Eligible work agreements', eligible));
        }
        details.append(field('Funding', grant), restrictions);
        grant.onchange = updateGrant;
      }
      scope.onchange = book.onchange = update;
      update();
      content.replaceChildren(back(doc.id), form('Add appropriation', [field('Department', scope),
        field('Appropriation title', caption), field('Accounting book or CC wallet', book), field('Allocation', allocation), details], async () => {
        const native = currency !== 'CC';
        await send('add-line', {target:doc.id, scope:scope.value, title:caption.value.trim(), currency,
          amount:units(allocation.value, currency), book:native ? book.value : null, expense:native ? expense.value : null,
          cash:native ? cash.value : null, grant:grant.value || null, restriction:native && grant.value ? restriction.value : null,
          eligible:grant.value ? [...eligible.selectedOptions].map(option => option.value) : []}, 'line');
        await show(doc.id);
        return 'Appropriation added.';
      }));
    }

    function propose(doc, line) {
      const agreements = doc.contracts.filter(row => row.scope === line.scope && row.currency === line.currency && row.kind === 'work'
        && (!line.grant || line.eligible.includes(row.id)));
      content.replaceChildren(back(doc.id), element('h3', line.title));
      if (!agreements.length) {
        content.append(element('p', 'No work agreement is eligible for this appropriation.'));
        return;
      }
      const contract = choices(agreements.map(byTitle));
      const cost = input(22);
      cost.inputMode = 'decimal';
      const due = input(10, 'date');
      due.min = doc.starts;
      due.max = doc.ends;
      const description = input(500);
      const payee = input(42);
      const fields = [field('Work agreement', contract), field('Work description', description), field('Principal', cost), field('Due date', due)];
      if (line.currency === 'CC') fields.push(field('Recipient wallet address', payee));
      content.append(form('Request spending authorization', fields, async () => {
        await send('propose', {target:doc.id, line:line.id, contract:contract.value, principal:units(cost.value, line.currency),
          due:due.value, purpose:description.value.trim(), payee:line.currency === 'CC' ? payee.value.trim() : null}, 'commitment');
        await show(doc.id);
        return 'Spending request sent for authorization.';
      }));
    }

    async function reconcile(doc, line, commitment = null) {
      const target = {target:doc.id, line:line.id, commitment:commitment?.id ?? null};
      const sources = await send('posting-choices', target);
      const purpose = commitment ? commitment.purpose : `Town grant ${line.id}`;
      const ledger = line.currency === 'CC';
      const heading = commitment ? 'Reconcile actual spending' : 'Reconcile restricted grant receipt';
      content.replaceChildren(back(doc.id), element('h3', heading), element('p', line.title),
        element('p', ledger ? 'Transfer purpose' : 'Accounting journal memo'), element('code', purpose));
      if (!sources.length) {
        content.append(element('p', ledger ? 'No matching posted town wallet transfers.' : 'No matching saved town Accounting journals.'));
        return;
      }
      const source = choices(sources.map(row => ({id:row.id, name:ledger ? `${amount(row.amount, 'CC')} · ${row.title}` : row.title})));
      content.append(form('Link posted receipt', [field(ledger ? 'Ledger transfer' : 'Accounting journal', source)], async () => {
        await send('post', {...target, source:source.value}, 'posting');
        await show(doc.id);
        return 'Posted receipt reconciled.';
      }));
    }

    async function townAccounts(doc) {
      const target = {target:doc.id};
      const issued = await send('accounts-issues', target);
      const through = input(10, 'date');
      through.min = doc.starts;
      through.max = [doc.ends, new Date().toISOString().slice(0,10)].sort()[0];
      through.value = through.max;
      content.replaceChildren(back(doc.id), element('h3', 'Town accounts'),
        form('Review public statement', [field('Reporting date', through)], async () => {
          const scope = {...target, through:through.value};
          const review = await send('accounts-preview', scope);
          content.replaceChildren(button('Back to town accounts', () => townAccounts(doc)),
            townAccountsSummary(document, review.figures), button('Publish statement', async () => {
              const statement = await send('accounts-publish', {...scope, fingerprint:review.fingerprint}, 'requestId');
              content.replaceChildren(button('Back to town accounts', () => townAccounts(doc)),
                townAccountsSummary(document, statement));
              return 'Statement published in Town Clerk.';
            }));
        }));
      if (issued.length && doc.council.length) {
        const statement = choices(issued.map(row => ({id:row.id,
          name:`${row.through} · ${new Date(row.issuedAt).toLocaleString()} · ${row.id.slice(0,8)}`})));
        const recipient = choices(doc.council);
        content.append(form('Send supporting records', [field('Published statement', statement), field('Town reviewer', recipient)], async () => {
          await send('accounts-send', {...target, statement:statement.value, recipient:recipient.value}, 'requestId');
          return 'Supporting records delivered in Records.';
        }));
      }
    }

    async function show(target) {
      const doc = await send('open', {target});
      const roles = new Set(doc.roles);
      const treasury = roles.has('treasurer');
      content.replaceChildren(button('Back to town budgets', list), element('h3', doc.title),
        element('p', `${doc.starts} to ${doc.ends}`));
      if (doc.adoption) {
        content.append(element('p', `Adopted by ${doc.adoption.by} · ${doc.adoption.resolution}`));
        if (treasury) content.append(button('Town accounts', () => townAccounts(doc)));
      }
      else {
        content.append(element('p', 'Draft budget'));
        if (roles.has('prepare')) content.append(button('Link a Contracts agreement', () => contractProjects(doc)),
          button('Add an appropriation', () => appropriation(doc)));
        if (roles.has('council') && doc.lines.length) {
          const resolution = element('textarea');
          resolution.maxLength = 2000;
          resolution.required = true;
          content.append(form('Adopt budget', [field('Council resolution', resolution)], async () => {
            await send('adopt', {target, resolution:resolution.value.trim()}, 'requestId');
            await show(target);
            return 'Council resolution recorded.';
          }));
        }
      }
      if (doc.forecast) content.append(panel('CC wallet forecast', figures([
        ['Available', doc.forecast.available], ['Planned payment principal', doc.forecast.principal],
        ['Planned transfer fees', doc.forecast.fees], ['After planned payments', doc.forecast.afterPayments]
      ], 'CC')));
      for (const line of doc.lines) {
        const totals = [['Appropriation', line.ceiling], ['Committed principal pending', line.committed],
          ['Committed fees pending', line.committedFees], ['Actual spent', line.actual], ['Fees paid', line.paidFees],
          ['Remaining spending authority', line.remaining]];
        if (line.grant) totals.push(['Restricted grant received', line.grantReceived], ['Restricted funds available', line.restrictedRemaining]);
        const article = panel(line.title, element('p', line.department), figures(totals, line.currency));
        if (doc.adoption && roles.has('department')) article.append(button('Request work', () => propose(doc, line)));
        if (doc.adoption && treasury && line.grant) article.append(button('Record grant receipt', () => reconcile(doc, line)));
        content.append(article);
      }
      for (const row of doc.commitments) {
        const line = doc.lines.find(item => item.id === row.line);
        const status = row.paid === row.principal ? 'Paid' : row.authorized ? `Authorized by ${row.authorizedBy}` : 'Awaiting authorization';
        const article = panel(row.title, element('p', `${line.title} · ${row.contract} · Due ${row.due}`),
          element('p', `${status} · Requested by ${row.requestedBy}`), figures([['Principal', row.principal],
            ['Transfer fee', row.fee], ['Reconciled principal', row.paid]], row.currency));
        if (row.payeeName) article.append(element('p', `Recipient ${row.payeeName}`));
        if (treasury && !row.authorized) article.append(button('Authorize commitment', async () => {
          await send('authorize', {target, commitment:row.id, fee:Number(row.fee)}, 'requestId');
          await show(target);
          return 'Spending authorized.';
        }));
        if (treasury && row.authorized && row.paid !== row.principal) {
          article.append(button('Record actual payment', () => reconcile(doc, line, row)));
        }
        content.append(article);
      }
      if (doc.contracts.length) {
        const agreements = element('ul');
        for (const row of doc.contracts) agreements.append(element('li', `${row.title} · ${amount(row.amount, row.currency)} · ${row.reference}`));
        content.append(panel('Contracts and grants', agreements));
      }
      if (doc.adoption && treasury && doc.council.length) {
        const recipient = choices(doc.council);
        content.append(form('File budget report in Records', [field('Council recipient', recipient)], async () => {
          await send('report', {target, recipient:recipient.value}, 'requestId', doc);
          return 'Budget report delivered in Records.';
        }));
      }
    }

    void run(async () => {
      context = await host.storage.accountFileContext();
      await list();
    });
  }
}
