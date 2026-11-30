"""Read the authenticated owner's accepted Accounting book through Files."""


import logging
import threading
import time

from uuid import UUID

from webos_storage.policy import Denied, exact, parts


def dispatch(store, principal, request):
    exact(request, ('resource','operation','path','revision','book','statement','reason','requestId','dirty'))
    if request['resource'] != 'accounting' or request['operation'] != 'undo-statement':
        raise Denied('Unknown Accounting operation')
    path = list(parts(request['path']))
    if not path or not path[-1].lower().endswith('.accountingbook'):
        raise Denied('Choose an Accounting project')
    if type(request['dirty']) is not bool or any(not isinstance(request[k],str) or not request[k]
        for k in ('revision','book','statement','reason','requestId')):
        raise Denied('Missing statement decision')
    reason = request['reason']
    if reason != reason.strip() or len(reason)>500 or str(UUID(request['requestId'])) != request['requestId']:
        raise Denied('Invalid statement decision')
    with store.tree(principal) as db:
        bound, = db.execute('SELECT webos_accounting.statement_bound(%s,%s)',(path,request['revision'])).fetchone()
        if not bound:
            return {'mode':'local'}
        if request['dirty']:
            return {'mode':'save-first'}
        revision, = db.execute('SELECT webos_accounting.undo_statement(%s,%s,%s,%s,%s,%s)',
            (path,request['revision'],request['book'],request['statement'],reason,request['requestId'])).fetchone()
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
