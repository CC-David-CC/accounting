"""Accounting projects and signed commands for the WebOS gateway."""


import base64
import logging
import re
import threading
import time

from uuid import UUID

from webos_storage.policy import Denied, exact, parts


MAX_PROJECT_BYTES = 32 * 1024 * 1024
PROJECT_FIELDS = {
    'project-list': ('after',),
    'project-open': ('project', 'expectedRevision'),
    'project-save': ('project', 'title', 'expectedRevision', 'data'),
}


def identifier(value):
    if not isinstance(value, str) or str(UUID(value)) != value:
        raise Denied('Expected a canonical identifier')
    return value


def project_revision(project, revision):
    if not isinstance(revision, str) or not re.fullmatch(re.escape(project) + r'\.[1-9][0-9]{0,18}', revision):
        raise Denied('Expected the accepted Accounting project revision')
    return revision


def project_receipt(row):
    project, title, revision, digest, size = row[:5]
    return {'id': str(project), 'title': title, 'acceptedRevision': revision, 'sha256': digest, 'bytes': size}


def project_request(store, principal, request):
    op = request['operation']
    exact(request, ('resource', 'operation', *PROJECT_FIELDS[op]))
    if op == 'project-list':
        after = request['after']
        with store.tree(principal) as db:
            rows = db.execute('SELECT * FROM webos_accounting.list_projects(%s)',
                              (None if after is None else identifier(after),)).fetchall()
        return {'projects': [project_receipt(row) for row in rows[:64]],
                'next': str(rows[63][0]) if len(rows) > 64 else None}

    project = identifier(request['project'])
    expected = request['expectedRevision']
    if expected is not None:
        project_revision(project, expected)
    if op == 'project-open':
        with store.tree(principal) as db:
            row = db.execute('SELECT * FROM webos_accounting.open_project(%s,%s)', (project, expected)).fetchone()
        return {**project_receipt(row), 'data': base64.b64encode(row[5]).decode('ascii')}

    title, encoded = request['title'], request['data']
    if not isinstance(title, str) or not 1 <= len(title) <= 120 or title != title.strip():
        raise Denied('Expected an Accounting project title')
    if not isinstance(encoded, str) or not 0 < len(encoded) <= 4 * ((MAX_PROJECT_BYTES + 2) // 3):
        raise Denied('Expected a bounded Accounting project')
    try:
        payload = base64.b64decode(encoded, validate=True)
    except ValueError:
        raise Denied('Invalid Accounting project encoding') from None
    with store.mutation(principal) as db:
        row = db.execute('SELECT * FROM webos_accounting.save_project(%s,%s,%s,%s)',
                         (project, title, expected, payload)).fetchone()
    if store.on_project_activity:
        store.on_project_activity(principal)
    return project_receipt(row)


def dispatch(store, principal, request):
    op = request.get('operation')
    if request.get('resource') != 'accounting':
        raise Denied('Unknown Accounting operation')
    if op in PROJECT_FIELDS:
        return project_request(store, principal, request)
    if op not in ('undo-statement', 'undo-app-statement'):
        raise Denied('Unknown Accounting operation')
    catalog = op == 'undo-app-statement'
    field = 'project' if catalog else 'path'
    exact(request, ('resource','operation',field,'revision','book','statement','reason','requestId','dirty'))
    if catalog:
        target = identifier(request['project'])
        project_revision(target, request['revision'])
    else:
        target = list(parts(request['path']))
        if not target or not target[-1].lower().endswith('.accountingbook'):
            raise Denied('Choose an Accounting project')
    if type(request['dirty']) is not bool or any(not isinstance(request[k],str) or not request[k]
        for k in ('revision','book','statement','reason','requestId')):
        raise Denied('Missing statement decision')
    reason = request['reason']
    if reason != reason.strip() or len(reason)>500:
        raise Denied('Invalid statement decision')
    identifier(request['requestId'])
    arguments = (target, request['revision'], request['book'], request['statement'], reason, request['requestId'])
    if catalog:
        if request['dirty']:
            return {'mode':'save-first'}
        with store.mutation(principal) as db:
            revision, = db.execute('SELECT webos_accounting.undo_app_statement(%s,%s,%s,%s,%s,%s)', arguments).fetchone()
    else:
        with store.tree(principal) as db:
            signed, = db.execute('SELECT webos_accounting.statement_bound(%s,%s)', arguments[:2]).fetchone()
            if not signed:
                return {'mode':'local'}
            if request['dirty']:
                return {'mode':'save-first'}
            revision, = db.execute('SELECT webos_accounting.undo_statement(%s,%s,%s,%s,%s,%s)', arguments).fetchone()
    if store.on_project_activity:
        store.on_project_activity(principal)
    return {'mode':'accepted','acceptedRevision':revision}


def read_native_project(db, names, item, ordinal):
    model, = db.execute('SELECT webos_accounting.open_native(%s,%s,%s)', (names, item, ordinal)).fetchone()
    return model


class PostingDelivery:
    """Drain persisted events while the destination owner's WebOS session remains valid."""

    def __init__(self, store):
        self.store = store
        self.sessions = {}
        self.condition = threading.Condition()
        self.stopped = False
        self.thread = threading.Thread(target=self.run, name='accounting-delivery', daemon=True)

    def notify(self, principal):
        with self.condition:
            if not self.stopped:
                self.sessions[principal.sub] = (time.monotonic(), principal)
                self.condition.notify()

    def close(self):
        with self.condition:
            self.stopped = True
            self.sessions.clear()
            self.condition.notify()

    def run(self):
        while True:
            with self.condition:
                if self.stopped:
                    return
                if not self.sessions:
                    self.condition.wait()
                    continue
                due, principal = min(self.sessions.values(), key=lambda pair: pair[0])
                if due > time.monotonic():
                    self.condition.wait(due - time.monotonic())
                    continue
                del self.sessions[principal.sub]
            if principal.deadline <= time.time():
                continue
            try:
                with self.store.tree(principal) as db:
                    delay, = db.execute('SELECT webos_accounting.advance()').fetchone()
            except Denied:
                continue
            except Exception:
                logging.getLogger(__name__).exception('Accounting delivery could not check pending events')
                delay = 15
            if delay is not None:
                with self.condition:
                    if not self.stopped:
                        self.sessions.setdefault(principal.sub, (time.monotonic() + max(0, delay), principal))
