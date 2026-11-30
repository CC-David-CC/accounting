import { el } from './dom.js';
import { openDialog } from './dialog.js';
import { field, selectInput } from './fields.js';
import { today } from '../lib/dates.js';
import { CURRENCIES } from '../lib/money.js';

export function bookTools({list, current, select, save}) {
  return el('button.btn.btn-sm', {type: 'button', onclick: choices}, 'Location books');

  function choices() {
    const active = current();
    const rows = list().map((book) => {
      const name = book.profile?.name ?? book.store.settings.company.name;
      const zone = book.profile?.timeZone ?? null;
      const context = `${book.store.settings.currency} · ${zone || 'Browser calendar'} · ${today(undefined, zone)}`;
      return el('div.row', {}, el('div.grow', {}, el('strong', {}, name), el('p.muted', {}, context)),
        el('button.btn', {type: 'button', disabled: book === active, onclick: () => { dialog.close(); select(book); }},
          book === active ? 'Current' : `Open ${name}`));
    });
    const dialog = openDialog({title: 'Location books', body: el('div.stack', {}, ...rows,
      el('div.row', {},
        el('button.btn', {type: 'button', onclick: () => { dialog.close(); editor(active); }}, active.profile ? 'Rename location' : 'Name current location'),
        el('button.btn.btn-primary', {type: 'button', onclick: () => { dialog.close(); editor(null); }}, 'Add location book')))});
  }

  function editor(existing) {
    const name = el('input.input', {type: 'text', name: 'location-name', maxlength: 80, required: true,
      value: existing?.profile?.name || '', placeholder: 'e.g. Los Angeles'});
    const zone = el('input.input', {type: 'text', name: 'location-zone', required: true, list: 'accounting-timezones',
      spellcheck: false, readOnly: !!existing?.profile, value: existing?.profile?.timeZone || '', placeholder: 'e.g. America/Los_Angeles'});
    const zones = Intl.supportedValuesOf?.('timeZone') ?? ['America/Los_Angeles', 'Asia/Tokyo', 'Europe/London'];
    const home = existing?.store.settings.currency ?? 'USD';
    const currency = selectInput({ariaLabel: 'Location currency', value: home, options: [...new Set([home, ...CURRENCIES])].map((code) => [code, code])});
    currency.disabled = !!existing?.store.hasCurrencyActivity();
    const error = el('p', {role: 'alert'});
    const form = el('form.stack', {onsubmit: (event) => {
      event.preventDefault();
      try {
        const book = save(existing, {name: name.value, zone: zone.value, currency: currency.value});
        dialog.close();
        select(book);
      } catch (failure) { error.textContent = failure.message; }
    }}, field('Name', name, {required: true}), field('IANA time zone', zone, {required: true}),
    el('datalist', {id: 'accounting-timezones'}, ...zones.map((value) => el('option', {value}))),
    field('Book currency', currency), error, el('button.btn.btn-primary', {type: 'submit'}, 'Save location book'));
    const dialog = openDialog({title: existing ? 'Location settings' : 'New location book', body: form});
  }
}
