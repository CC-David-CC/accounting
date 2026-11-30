import { isBookTimeZone } from './dates.js';
import { newId } from './ids.js';

export function bookProfile(name, zone, id = newId()) {
  const label = String(name ?? '').trim();
  const timeZone = String(zone ?? '').trim();
  if (!label || label.length > 80 || !isBookTimeZone(timeZone) || typeof id !== 'string' || !/^[A-Za-z0-9_-]{1,64}$/.test(id)) {
    throw Error('Enter a location book name and a valid IANA time zone.');
  }
  return {id, name: label, timeZone};
}

export function projectBooks(project) {
  if (!project) return [{profile: null, document: null}];
  const secondary = project.books === undefined ? [] : project.books;
  if (!Array.isArray(secondary)) throw Error('Invalid location books.');
  const entries = [{profile: project.location ?? null, document: project}, ...secondary];
  const ids = new Set(), names = new Set();
  return entries.map(({profile, document}, index) => {
    if (!document || (index && (!profile || document.books !== undefined || document.location !== undefined))) {
      throw Error('Invalid location book.');
    }
    if (!profile) {
      if (document.backup?.settings?.timeZone != null) throw Error('Missing accounting location.');
      return {profile: null, document};
    }
    const normalized = bookProfile(profile.name, profile.timeZone, profile.id);
    const name = normalized.name.toLowerCase();
    if (normalized.id !== profile.id || normalized.name !== profile.name || normalized.timeZone !== profile.timeZone
      || normalized.timeZone !== document.backup?.settings?.timeZone || ids.has(normalized.id) || names.has(name)) {
      throw Error('Invalid or duplicate accounting location.');
    }
    ids.add(normalized.id);
    names.add(name);
    return {profile: normalized, document};
  });
}
