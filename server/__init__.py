"""Accounting projects and signed commands for the WebOS gateway."""


import base64
import logging
import re
import threading
import time

from datetime import date
from decimal import Decimal
from uuid import UUID

from aiohttp import web
import psycopg
from psycopg.types.json import Jsonb

from webos_storage.policy import Denied, exact, integer, parts
from webos_storage.team_projects import TEAM_CATALOG_FIELDS, dispatch_project


MAX_PROJECT_BYTES = 32 * 1024 * 1024
PROJECT_FIELDS = {
    'project-list': ('after',),
    'project-open': ('project', 'expectedRevision'),
    'project-save': ('project', 'title', 'expectedRevision', 'data'),
}
BUDGET_FIELDS = {
    'budget-list': (),
    'budget-start': ('target', 'team', 'item', 'expected', 'title', 'starts', 'ends'),
    'budget-open': ('target',),
    'budget-accounts': ('target',),
    'budget-contract-options': ('target', 'item', 'expected'),
    'budget-add-contract': ('target', 'record', 'scope', 'item', 'expected', 'contractKey', 'kind'),
    'budget-add-line': ('target', 'line', 'scope', 'title', 'currency', 'amount', 'book', 'expense', 'cash',
                        'grant', 'restriction', 'eligible'),
    'budget-adopt': ('target', 'requestId', 'resolution'),
    'budget-propose': ('target', 'commitment', 'line', 'contract', 'principal', 'due', 'purpose', 'payee'),
    'budget-authorize': ('target', 'commitment', 'requestId', 'fee'),
    'budget-posting-choices': ('target', 'line', 'commitment'),
    'budget-post': ('target', 'posting', 'line', 'commitment', 'source'),
    'budget-report': ('target', 'requestId', 'recipient'),
    'budget-accounts-preview': ('target', 'through'),
    'budget-accounts-publish': ('target', 'through', 'requestId', 'fingerprint'),
    'budget-accounts-issues': ('target',),
    'budget-accounts-send': ('target', 'statement', 'requestId', 'recipient'),
}
BUDGET_READS = ('budget-list', 'budget-open', 'budget-accounts', 'budget-contract-options', 'budget-posting-choices',
                'budget-accounts-preview', 'budget-accounts-issues')
BUDGET_UUID_FIELDS = ('target', 'team', 'item', 'record', 'scope', 'line', 'grant', 'requestId',
                      'commitment', 'contract', 'posting', 'statement')
BUDGET_TEXT_LIMITS = {'title': 120, 'contractKey': 160, 'currency': 3, 'kind': 5, 'book': 160, 'expense': 160,
                      'cash': 160, 'restriction': 160, 'resolution': 2000, 'purpose': 500, 'payee': 42,
                      'source': 180, 'recipient': 41}
# The budget functions reserve these SQL states for fixed, user-facing messages.
BUDGET_ERRORS = {'WB403': web.HTTPForbidden, 'WB404': web.HTTPNotFound, 'WB409': web.HTTPConflict,
                 'WB422': web.HTTPUnprocessableEntity}

TENDER_SOURCE = ('project', 'revision')
TENDER_FIELDS = {
    'tender-list': (),
    'tender-details': ('tender',),
    'tender-prepare': ('team', *TENDER_SOURCE),
    'tender-publish': ('tender', 'team', *TENDER_SOURCE, 'original', 'terms'),
    'tender-records': ('tender', *TENDER_SOURCE),
    'tender-submit': ('tender', 'entry', *TENDER_SOURCE, 'original', 'amount', 'note'),
    'tender-seal': ('tender',),
    'tender-select': ('tender', 'entry', 'note'),
    'tender-contracts': ('tender', *TENDER_SOURCE),
    'tender-award': ('tender', 'entry', *TENDER_SOURCE, 'agreement', 'document', 'digest', 'note'),
    'tender-works': ('tender',),
    'tender-link': ('tender', 'works'),
    'tender-accounts': ('tender', *TENDER_SOURCE),
    'tender-bind-accounts': ('tender', *TENDER_SOURCE, 'book', 'cost', 'cash', 'hold'),
    'tender-pdf': ('tender', 'kind', 'entry'),
    'tender-post': ('tender', 'entry', 'milestone', 'stage', 'reference', 'day', 'amount', *TENDER_SOURCE, 'original'),
}
TENDER_READS = ('tender-list', 'tender-details', 'tender-prepare', 'tender-records', 'tender-contracts',
                'tender-works', 'tender-accounts', 'tender-pdf')
SHARED_SOURCE = ('project', 'revision')
SHARED_FIELDS = {
    'shared-list': (),
    'shared-details': ('service',),
    'shared-pdf': ('service',),
    'shared-options': ('team', *SHARED_SOURCE),
    'shared-offer': ('service', 'team', *SHARED_SOURCE, 'terms'),
    'shared-partner-options': ('service', 'team'),
    'shared-accept': ('service', 'team', 'treasurer', 'digest'),
    'shared-report': ('service', 'assignment', 'units', 'note'),
    'shared-confirm': ('service', 'digest'),
    'shared-accounts': ('service', *SHARED_SOURCE),
    'shared-bind-ledger': ('service', *SHARED_SOURCE, 'book', 'expense', 'fee', 'wallet'),
    'shared-attach': ('service', 'reference'),
}
SHARED_READS = ('shared-list', 'shared-details', 'shared-pdf', 'shared-options', 'shared-partner-options',
                'shared-accounts')
RESTRICTED_FIELDS = {
    'restricted-list': (),
    'restricted-details': ('award',),
    'restricted-options': ('team', *TENDER_SOURCE),
    'restricted-offer': ('award', 'team', *TENDER_SOURCE, 'terms'),
    'restricted-accept': ('award', 'team', 'digest'),
    'restricted-original': ('award', 'expenseId'),
    'restricted-expense-options': ('award', *TENDER_SOURCE),
    'restricted-submit': ('award', 'expenseId', *TENDER_SOURCE, 'entry', 'vendor'),
    'restricted-decide': ('award', 'expenseId', 'approve', 'note'),
    'restricted-account-options': ('award', *TENDER_SOURCE),
    'restricted-bind': ('award', *TENDER_SOURCE, 'book', 'mapping'),
    'restricted-post': ('award', 'expenseId', 'reference'),
    'restricted-publish': ('award', 'requestId'),
}
RESTRICTED_READS = ('restricted-list', 'restricted-details', 'restricted-options', 'restricted-original',
                    'restricted-expense-options', 'restricted-account-options')
EXTERNAL_FX_FIELDS = {
    'external-fx-list': (),
    'external-fx-people': ('team',),
    'external-fx-details': ('exchange',),
    'external-fx-start': ('exchange', 'team', 'title', 'processor', 'bookkeeper'),
    'external-fx-originals': ('exchange', *TENDER_SOURCE),
    'external-fx-submit': ('exchange', *TENDER_SOURCE, 'original', 'digest', 'facts'),
    'external-fx-download': ('exchange', 'rateId'),
    'external-fx-books': ('exchange', 'side', *TENDER_SOURCE),
    'external-fx-bind': ('exchange', 'side', *TENDER_SOURCE, 'book', 'mapping'),
    'external-fx-post': ('exchange', 'proof'),
    'external-fx-rate-save': ('exchange', 'rateId', 'date', 'quote', 'basis'),
    'external-fx-publish': ('exchange', 'rateId', 'requestId'),
}
EXTERNAL_FX_READS = ('external-fx-list', 'external-fx-people', 'external-fx-details', 'external-fx-originals',
                     'external-fx-download', 'external-fx-books')
CUSTODY_FIELDS = {
    'custody-list': (),
    'custody-overview': ('pool',),
    'custody-details': ('holding',),
    'custody-books': ('team', 'currency', *TENDER_SOURCE),
    'custody-start': ('pool', 'team', 'title', 'currency', *TENDER_SOURCE, 'book', 'bank', 'liability'),
    'custody-options': ('pool', *TENDER_SOURCE),
    'custody-offer': ('holding', 'pool', *TENDER_SOURCE, 'terms'),
    'custody-accept': ('holding', 'proof'),
    'custody-pdf': ('holding', 'movementId'),
    'custody-order-request': ('holding', 'orderId', 'kind', 'amount', 'reference', 'scope'),
    'custody-authorize': ('holding', 'orderId', 'proof'),
    'custody-leases': ('holding', *TENDER_SOURCE),
    'custody-link-lease': ('holding', *TENDER_SOURCE, 'book', 'lease'),
    'custody-native': ('holding',),
    'custody-attach': ('holding', 'requestId', 'event'),
    'custody-originals': ('holding', *TENDER_SOURCE),
    'custody-record': ('holding', 'requestId', *TENDER_SOURCE, 'evidence'),
}
CUSTODY_READS = ('custody-list', 'custody-overview', 'custody-details', 'custody-books', 'custody-options',
                 'custody-pdf', 'custody-leases', 'custody-native', 'custody-originals')
COMMERCIAL_LOAN_FIELDS = {
    'commercial-loan-list': (),
    'commercial-loan-options': ('team', *TENDER_SOURCE),
    'commercial-loan-details': ('loan',),
    'commercial-loan-offer': ('loan', 'team', *TENDER_SOURCE, 'terms'),
    'commercial-loan-accept': ('loan', 'proof', 'bookkeeper'),
    'commercial-loan-pdf': ('loan',),
    'commercial-loan-attach': ('loan', 'installment', 'reference'),
    'commercial-loan-books': ('loan', 'side', *TENDER_SOURCE),
    'commercial-loan-bind': ('loan', 'side', *TENDER_SOURCE, 'book', 'mapping'),
    'commercial-loan-post': ('loan', 'side', 'reference'),
}
COMMERCIAL_LOAN_READS = ('commercial-loan-list', 'commercial-loan-options', 'commercial-loan-details',
                         'commercial-loan-pdf', 'commercial-loan-books')
INTERCOMPANY_FIELDS = {
    'intercompany-list': (),
    'intercompany-choices': ('trade',),
    'intercompany-open': ('report',),
    'intercompany-publish': ('trade', 'report', 'through', 'sellerProject', 'sellerBook', 'sellerRevision',
                             'buyerProject', 'buyerBook', 'buyerRevision'),
}
FORECAST_FIELDS = {
    'forecast-list': (),
    'forecast-scopes': (),
    'forecast-options': ('business', 'scope'),
    'forecast-register': ('id', 'business', 'scope', 'title', 'sources'),
    'forecast-open': ('id', 'through'),
    'forecast-plan-payment': ('id', 'payment', 'title', 'due', 'recipientType', 'recipient', 'principal'),
    'forecast-cancel-payment': ('id', 'payment'),
}
REGIONAL_FIELDS = {
    'regional-dashboard': (),
    'regional-options': ('business', 'scope'),
    'regional-local-open': ('id',),
    'regional-group-open': ('id',),
    'regional-issue-local': ('id', 'business', 'scope', 'title', 'starts', 'through', 'accounting', 'inventory'),
    'regional-issue-group': ('id', 'title', 'currency', 'locals', 'rates', 'trades'),
}
OWNER_PACKET_FIELDS = {
    'owner-packet-options': (),
    'owner-packet-list': (),
    'owner-packet-read': ('id',),
    'owner-packet-content': ('id',),
    'owner-packet-issue': ('id', 'business', 'project', 'revision', 'book', 'owner', 'title', 'starts', 'through', 'property'),
}
LOAN_MAX_CC = 90_071_992_547_409


def identifier(value):
    if not isinstance(value, str) or str(UUID(value)) != value:
        raise Denied('Expected a canonical identifier')
    return value


def project_revision(project, revision):
    if not isinstance(revision, str) or not re.fullmatch(re.escape(project) + r'\.[1-9][0-9]{0,18}', revision):
        raise Denied('Expected the accepted Accounting project revision')
    return revision


def budget_value(request, field):
    value = request[field]
    if value is None and (field in ('grant', 'book', 'expense', 'cash', 'restriction', 'payee')
                          or (field == 'commitment' and request['operation'] in ('budget-post', 'budget-posting-choices'))):
        return None
    if field in BUDGET_UUID_FIELDS:
        return UUID(identifier(value))
    if field == 'expected':
        return project_revision(identifier(request['item']), value)
    if field in ('amount', 'principal', 'fee'):
        return integer(value, 0 if field == 'fee' else 1, 9_007_199_254_740_991)
    if field in ('starts', 'ends', 'due', 'through'):
        if not isinstance(value, str) or not re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}', value):
            raise Denied('Choose a valid fiscal date')
        try:
            return date.fromisoformat(value)
        except ValueError:
            raise Denied('Choose a valid fiscal date') from None
    if field == 'fingerprint':
        if isinstance(value, str) and re.fullmatch(r'[0-9a-f]{64}', value):
            return value
        raise Denied('Review the statement before publishing it')
    if field == 'eligible':
        if not isinstance(value, list) or len(value) > 100:
            raise Denied('Choose up to 100 eligible contracts')
        return [UUID(identifier(item)) for item in value]
    if not isinstance(value, str) or value != value.strip() or not 0 < len(value) <= BUDGET_TEXT_LIMITS[field]:
        raise Denied('Check the town budget form')
    return value


def budget_request(store, principal, request):
    op = request['operation']
    fields = BUDGET_FIELDS[op]
    exact(request, ('resource', 'operation', *fields))
    values = tuple(budget_value(request, field) for field in fields)
    command = op.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    transaction = store.tree if op in BUDGET_READS else store.mutation
    try:
        with transaction(principal) as db:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
    except psycopg.Error as error:
        public = BUDGET_ERRORS.get(error.sqlstate)
        if public is None:
            raise
        raise public(text=error.diag.message_primary) from error
    return result


def tender_text(value, limit):
    if not isinstance(value, str) or not 1 <= len(value.strip()) <= limit or re.search(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]', value):
        raise Denied('Enter valid tender details')
    return value.strip()


def tender_person(value):
    if not isinstance(value, str) or not value.startswith('user:'):
        raise Denied('Choose a named participant')
    identifier(value[5:])
    return value


def tender_terms(value):
    if not isinstance(value, dict):
        raise Denied('Review the published tender terms')
    exact(value, ('title', 'currency', 'holdBps', 'deadline', 'bidders', 'evaluator', 'lead', 'payer'))
    currency = value['currency']
    if not isinstance(currency, str) or not re.fullmatch(r'[A-Z]{3}', currency):
        raise Denied('Choose the native tender currency')
    if not isinstance(value['bidders'], list) or not 2 <= len(value['bidders']) <= 30:
        raise Denied('Choose between two and thirty invited bidders')
    return Jsonb(dict(title=tender_text(value['title'], 160), currency=currency,
        holdBps=integer(value['holdBps'], 0, 9999), deadline=budget_value({'starts':value['deadline']}, 'starts').isoformat(),
        bidders=[tender_person(person) for person in value['bidders']],
        evaluator=tender_person(value['evaluator']), lead=tender_person(value['lead']), payer=tender_person(value['payer'])))


def tender_value(request, field):
    value = request[field]
    if field == 'entry' and value is None and request['operation']=='tender-pdf':
        return None
    if field in ('tender', 'entry', 'team', 'project', 'works', 'milestone'):
        return UUID(identifier(value))
    if field == 'revision':
        return project_revision(identifier(request['project']), value)
    if field == 'terms':
        return tender_terms(value)
    if field == 'amount':
        return integer(value, 1, 9_007_199_254_740_991)
    if field == 'day':
        return budget_value({'starts':value}, 'starts')
    if field == 'digest' and isinstance(value, str) and re.fullmatch(r'[a-f0-9]{64}', value):
        return value
    if field == 'kind' and value in ('scope', 'bid', 'award', 'payment'):
        return value
    if field == 'stage' and value in ('installment', 'release'):
        return value
    limits = {'note':1000, 'original':420, 'agreement':160, 'document':160, 'book':160,
              'cost':160, 'cash':160, 'hold':160, 'reference':160}
    if field in limits:
        return tender_text(value, limits[field])
    raise Denied('Review the tender form')


def tender_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for procurement tenders')
    operation = request['operation']
    fields = TENDER_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    values = tuple(tender_value(request, field) for field in fields)
    transaction = store.tree if operation in TENDER_READS else store.mutation
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
    if operation=='tender-post' and store.on_project_activity:
        store.on_project_activity(principal)
    return result


def shared_terms(value):
    if not isinstance(value, dict):
        raise Denied('Review the shared service agreement')
    exact(value, ('partner', 'enterprise', 'operator', 'treasurer', 'rate', 'hostVisit', 'partnerVisit',
                  'contract', 'document', 'pdf', 'unit'))
    if not isinstance(value['pdf'], str) or not re.fullmatch(r'[a-f0-9]{64}', value['pdf']):
        raise Denied('Choose the original agreement PDF')
    return Jsonb({
        **{field: tender_person(value[field]) for field in ('partner', 'operator', 'treasurer')},
        **{field: identifier(value[field]) for field in ('enterprise', 'hostVisit', 'partnerVisit')},
        **{field: tender_text(value[field], 160) for field in ('contract', 'document')},
        'pdf': value['pdf'],
        'rate': integer(value['rate'], 1, 1_000_000),
        'unit': tender_text(value['unit'], 80),
    })


def shared_value(request, field):
    value = request[field]
    if field in ('service', 'team', 'project', 'assignment'):
        return UUID(identifier(value))
    if field == 'revision':
        return project_revision(identifier(request['project']), value)
    if field == 'terms':
        return shared_terms(value)
    if field == 'units':
        return integer(value, 1, 1_000_000)
    if field == 'treasurer':
        return tender_person(value)
    if field == 'digest':
        if isinstance(value, str) and re.fullmatch(r'[a-f0-9]{64}', value):
            return value
        raise Denied('Review the exact signed evidence')
    return tender_text(value, 1000 if field == 'note' else 160)


def shared_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for shared services')
    operation = request['operation']
    fields = SHARED_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    values = tuple(shared_value(request, field) for field in fields)
    transaction = store.tree if operation in SHARED_READS else store.mutation
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
    if operation == 'shared-attach' and store.on_project_activity:
        store.on_project_activity(principal)
    return result


def restricted_digest(value):
    if not isinstance(value, str) or not re.fullmatch('[a-f0-9]{64}', value):
        raise Denied('Review the exact award or receipt')
    return value


def restricted_terms(value):
    if not isinstance(value, dict):
        raise Denied('Review the grant terms')
    exact(value, ('recipient', 'lead', 'agreement', 'document', 'pdf', 'categories'))
    categories = value['categories']
    if not isinstance(categories, dict) or not 1 <= len(categories) <= 25:
        raise Denied('Choose from one to 25 eligible expense categories')
    return Jsonb({
        'recipient': tender_person(value['recipient']),
        'lead': tender_person(value['lead']),
        'agreement': tender_text(value['agreement'], 160),
        'document': tender_text(value['document'], 160),
        'pdf': restricted_digest(value['pdf']),
        'categories': {tender_text(name, 100): integer(amount, 1, 90_071_992_547_409)
                       for name, amount in categories.items()},
    })


def restricted_value(request, field):
    value = request[field]
    if field == 'expenseId' and value is None and request['operation'] in ('restricted-original', 'restricted-post'):
        return None
    if field in ('award', 'expenseId', 'project', 'team', 'vendor', 'requestId'):
        return UUID(identifier(value))
    if field == 'revision':
        return project_revision(identifier(request['project']), value)
    if field == 'terms':
        return restricted_terms(value)
    if field == 'digest':
        return restricted_digest(value)
    if field == 'mapping':
        if not isinstance(value, dict):
            raise Denied('Choose the grant accounts')
        exact(value, ('wallet', 'restricted', 'program', 'income', 'fees'))
        return Jsonb({key: tender_text(account, 160) for key, account in value.items()})
    if field == 'approve':
        if type(value) is not bool:
            raise Denied('Choose an expense decision')
        return value
    return tender_text(value, 500 if field == 'note' else 160)


def restricted_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for restricted grants')
    operation = request['operation']
    fields = RESTRICTED_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    values = tuple(restricted_value(request, field) for field in fields)
    transaction = store.tree if operation in RESTRICTED_READS else store.mutation
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        try:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text='This grant action is unavailable to your account') from error
        except psycopg.Error as error:
            if error.sqlstate == 'WF409':
                raise web.HTTPConflict(text=error.diag.message_primary) from error
            raise
    if operation == 'restricted-post' and store.on_project_activity:
        store.on_project_activity(principal)
    return result


def external_fx_day(value):
    if isinstance(value, str) and re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}', value):
        try:
            return date.fromisoformat(value)
        except ValueError:
            pass
    raise Denied('Choose a valid exchange or reporting date')


def external_fx_facts(value):
    if not isinstance(value, dict):
        raise Denied('Review the completed outside exchange')
    currencies = ('sentCurrency', 'receivedCurrency')
    principal = ('sentMinor', 'receivedMinor')
    fees = ('sentFeeMinor', 'receivedFeeMinor')
    exact(value, ('reference', 'date', *currencies, *principal, *fees))
    if any(not isinstance(value[k], str) or not re.fullmatch('[A-Z]{3}', value[k]) or value[k] == 'XCC' for k in currencies):
        raise Denied('Enter the two outside bank currency codes')
    return Jsonb({
        'reference': tender_text(value['reference'], 120),
        'date': external_fx_day(value['date']).isoformat(),
        **{k: value[k] for k in currencies},
        **{k: integer(value[k], 1, 90_071_992_547_409) for k in principal},
        **{k: integer(value[k], 0, 90_071_992_547_409) for k in fees},
    })


def external_fx_value(request, field):
    value = request[field]
    if field == 'rateId' and value is None and request['operation'] == 'external-fx-download':
        return None
    if field in ('exchange', 'team', 'project', 'rateId', 'requestId'):
        return UUID(identifier(value))
    if field == 'revision':
        return project_revision(identifier(request['project']), value)
    if field in ('processor', 'bookkeeper'):
        return tender_person(value)
    if field in ('digest', 'proof'):
        return restricted_digest(value)
    if field == 'facts':
        return external_fx_facts(value)
    if field == 'date':
        return external_fx_day(value)
    if field == 'quote':
        if not isinstance(value, str) or not re.fullmatch(r'[0-9]{1,10}([.][0-9]{1,8})?', value) or Decimal(value) <= 0:
            raise Denied('Enter a positive reporting rate with up to eight decimal places')
        return Decimal(value)
    if field == 'mapping':
        if not isinstance(value, dict):
            raise Denied('Choose the exchange accounts')
        exact(value, ('bank', 'clearing', 'fee'))
        return Jsonb({key: None if key == 'fee' and account is None else tender_text(account, 160)
                      for key, account in value.items()})
    if field == 'side':
        if value not in ('sent', 'received'):
            raise Denied('Choose the sent or received currency')
        return value
    return tender_text(value, 500 if field == 'basis' else 384 if field == 'original' else 160)


def external_fx_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for outside currency exchange')
    operation = request['operation']
    fields = EXTERNAL_FX_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    values = tuple(external_fx_value(request, field) for field in fields)
    transaction = store.tree if operation in EXTERNAL_FX_READS else store.mutation
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        try:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text='This outside exchange action is unavailable to your account') from error
        except psycopg.Error as error:
            if error.sqlstate == 'WF409':
                raise web.HTTPConflict(text=error.diag.message_primary) from error
            raise
    if operation == 'external-fx-post' and store.on_project_activity:
        store.on_project_activity(principal)
    return result


def custody_terms(value):
    if not isinstance(value, dict):
        raise Denied('Review the original custody agreement')
    exact(value, ('beneficiary', 'kind', 'agreement', 'document', 'digest', 'refundTo', 'releaseTo'))
    kind = value['kind']
    if kind not in ('lease-deposit', 'restricted-funds', 'client-funds'):
        raise Denied('Choose the kind of funds held')
    release_to = value['releaseTo']
    if (kind == 'lease-deposit') != (release_to is None):
        raise Denied('Choose the destinations allowed by these custody terms')
    return Jsonb({
        'beneficiary': tender_person(value['beneficiary']), 'kind': kind,
        'agreement': tender_text(value['agreement'], 160), 'document': tender_text(value['document'], 160),
        'digest': restricted_digest(value['digest']), 'refundTo': tender_text(value['refundTo'], 160),
        'releaseTo': None if release_to is None else tender_text(release_to, 160),
    })


def custody_evidence(value):
    if not isinstance(value, dict):
        raise Denied('Review the original cleared bank receipt')
    exact(value, ('kind', 'amount', 'day', 'reference', 'orderId', 'original', 'digest'))
    if value['kind'] not in ('deposit', 'release', 'refund'):
        raise Denied('Choose a custody movement')
    return Jsonb({
        'kind': value['kind'], 'amount': integer(value['amount'], 1, 90_071_992_547_409),
        'day': external_fx_day(value['day']).isoformat(), 'reference': tender_text(value['reference'], 120),
        'orderId': None if value['orderId'] is None else identifier(value['orderId']),
        'original': tender_text(value['original'], 384), 'digest': restricted_digest(value['digest']),
    })


def custody_value(request, field):
    value = request[field]
    if field == 'movementId' and value is None:
        return None
    if field in ('pool', 'holding', 'team', 'project', 'movementId', 'orderId', 'requestId', 'event'):
        return UUID(identifier(value))
    if field == 'revision':
        return project_revision(identifier(request['project']), value)
    if field == 'currency':
        if isinstance(value, str) and re.fullmatch('[A-Z]{3}', value) and value != 'XCC':
            return value
        raise Denied('Choose the custody bank currency')
    if field == 'terms':
        return custody_terms(value)
    if field == 'evidence':
        return custody_evidence(value)
    if field == 'proof':
        return restricted_digest(value)
    if field == 'amount':
        return integer(value, 1, 90_071_992_547_409)
    if field == 'kind':
        if value in ('release', 'refund'):
            return value
        raise Denied('Choose a release or refund')
    return tender_text(value, 500 if field == 'scope' else 120 if field == 'reference' else 160)


def custody_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for beneficiary custody')
    operation = request['operation']
    fields = CUSTODY_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    values = tuple(custody_value(request, field) for field in fields)
    transaction = store.tree if operation in CUSTODY_READS else store.mutation
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        try:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text='This custody action is unavailable to your account') from error
        except psycopg.Error as error:
            if error.sqlstate == 'WF409':
                raise web.HTTPConflict(text=error.diag.message_primary) from error
            raise
    if operation == 'custody-record' and store.on_project_activity:
        store.on_project_activity(principal)
    return result


def commercial_loan_terms(value):
    if not isinstance(value, dict):
        raise Denied('Review the original loan and its schedule')
    exact(value, ('borrower', 'borrowerSigner', 'bookkeeper', 'agreement', 'document', 'digest', 'schedule'))
    schedule = value['schedule']
    if (not isinstance(schedule, list) or not 1 <= len(schedule) <= 60
            or any(not isinstance(row, dict) for row in schedule)):
        raise Denied('Enter one to sixty installments')
    installments = []
    for row in schedule:
        exact(row, ('dueOn', 'principal', 'interest'))
        installments.append({
            'dueOn': external_fx_day(row['dueOn']).isoformat(),
            'principal': integer(row['principal'], 1, LOAN_MAX_CC),
            'interest': integer(row['interest'], 0, LOAN_MAX_CC),
        })
    return Jsonb({
        'borrower': identifier(value['borrower']), 'borrowerSigner': tender_person(value['borrowerSigner']),
        'bookkeeper': tender_person(value['bookkeeper']), 'agreement': tender_text(value['agreement'], 160),
        'document': tender_text(value['document'], 160), 'digest': restricted_digest(value['digest']),
        'schedule': installments,
    })


def commercial_loan_value(request, field):
    value = request[field]
    if field in ('loan', 'team', 'project'):
        return UUID(identifier(value))
    if field == 'revision':
        return project_revision(identifier(request['project']), value)
    if field == 'terms':
        return commercial_loan_terms(value)
    if field == 'proof':
        return restricted_digest(value)
    if field == 'bookkeeper':
        return tender_person(value)
    if field == 'installment':
        return None if value is None else integer(value, 1, 60)
    if field == 'side':
        if value in ('lender', 'borrower'):
            return value
        raise Denied('Choose the lender or borrower book')
    if field == 'mapping':
        accounts = ('wallet', 'principal', 'interest', 'fee')
        if not isinstance(value, dict):
            raise Denied('Choose the loan’s Accounting accounts')
        exact(value, accounts)
        return Jsonb({key: tender_text(value[key], 160) for key in accounts})
    if field == 'reference':
        if isinstance(value, str) and re.fullmatch(r'transfer:[a-f0-9]{64}', value):
            return value
        raise Denied('Enter a posted Ledger transfer reference')
    return tender_text(value, 160)


def commercial_loan_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for commercial loans')
    operation = request['operation']
    fields = COMMERCIAL_LOAN_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    values = tuple(commercial_loan_value(request, field) for field in fields)
    transaction = store.tree if operation in COMMERCIAL_LOAN_READS else store.mutation
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        try:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text='This loan action is unavailable to your account') from error
        except psycopg.Error as error:
            if error.sqlstate == 'WF409':
                raise web.HTTPConflict(text=error.diag.message_primary) from error
            raise
    if operation == 'commercial-loan-post' and store.on_project_activity:
        store.on_project_activity(principal)
    return result


def project_receipt(row):
    project, title, revision, digest, size = row[:5]
    return {'id': str(project), 'title': title, 'acceptedRevision': revision, 'sha256': digest, 'bytes': size}


def intercompany_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for intercompany reports')
    operation = request['operation']
    fields = INTERCOMPANY_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    if operation == 'intercompany-publish':
        seller = identifier(request['sellerProject'])
        buyer = identifier(request['buyerProject'])
        values = (UUID(identifier(request['trade'])), UUID(identifier(request['report'])),
                  external_fx_day(request['through']), UUID(seller), tender_text(request['sellerBook'], 160),
                  project_revision(seller, request['sellerRevision']), UUID(buyer),
                  tender_text(request['buyerBook'], 160), project_revision(buyer, request['buyerRevision']))
        transaction = store.mutation
    else:
        values = tuple(UUID(identifier(request[field])) for field in fields)
        transaction = store.tree
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        try:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text=error.diag.message_primary) from error
        except psycopg.errors.InvalidParameterValue as error:
            raise web.HTTPBadRequest(text=error.diag.message_primary) from error
        except psycopg.Error as error:
            if error.sqlstate == 'WF409':
                raise web.HTTPConflict(text=error.diag.message_primary) from error
            raise
    return result


def forecast_sources(value):
    if not isinstance(value, list) or not 1 <= len(value) <= 24:
        raise Denied('Choose saved sources for the forecast')
    references = []
    for source in value:
        if not isinstance(source, dict) or source.get('kind') not in ('accounting', 'contracts', 'inventory', 'invoicing'):
            raise Denied('Choose a supported forecast project')
        kind = source['kind']
        fields = ('kind', 'project', 'revision', 'book')
        exact(source, (*fields, 'agreements') if kind == 'contracts' else fields)
        project = identifier(source['project'])
        book = tender_text(source['book'], 160) if kind == 'accounting' else ''
        if source['book'] != book:
            raise Denied('Select the original forecast book')
        reference = dict(kind=kind, project=project, revision=project_revision(project, source['revision']), book=book)
        if kind == 'contracts':
            items = source['agreements']
            if not isinstance(items, list) or not 1 <= len(items) <= 120 or any(not isinstance(item, dict) for item in items):
                raise Denied('Choose recorded forecast obligations')
            obligations = []
            for item in items:
                exact(item, ('agreement', 'obligation'))
                obligations.append({key: tender_text(item[key], 64) for key in ('agreement', 'obligation')})
            reference['agreements'] = sorted(obligations, key=lambda item: item['agreement'])
        references.append(reference)
    return Jsonb(references)


def forecast_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for the cash forecast')
    operation = request['operation']
    fields = FORECAST_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    if operation == 'forecast-plan-payment':
        recipient_type = request['recipientType']
        if recipient_type not in ('account', 'organization'):
            raise Denied('Choose an account or organization recipient')
        recipient = (identifier(request['recipient']) if recipient_type == 'organization'
                     else tender_text(request['recipient'], 80))
        principal_amount = request['principal']
        if not isinstance(principal_amount, str) or not re.fullmatch(r'[1-9][0-9]{0,13}', principal_amount):
            raise Denied('Enter a whole CC principal')
        values = (UUID(identifier(request['id'])), UUID(identifier(request['payment'])), tender_text(request['title'], 120),
                  external_fx_day(request['due']), recipient_type, recipient, integer(int(principal_amount), 1, LOAN_MAX_CC))
    else:
        values = tuple(forecast_sources(request[field]) if field == 'sources' else
                       tender_text(request[field], 120) if field == 'title' else
                       external_fx_day(request[field]) if field == 'through' else
                       UUID(identifier(request[field])) for field in fields)
    writes = ('forecast-register', 'forecast-plan-payment', 'forecast-cancel-payment')
    transaction = store.mutation if operation in writes else store.tree
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in fields)
    with transaction(principal) as db:
        try:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text=error.diag.message_primary) from error
        except psycopg.errors.InvalidParameterValue as error:
            raise web.HTTPBadRequest(text=error.diag.message_primary) from error
        except psycopg.Error as error:
            if error.sqlstate == 'WF409':
                raise web.HTTPConflict(text=error.diag.message_primary) from error
            raise
    return {'id': str(result)} if operation == 'forecast-register' else result


def regional_source(value, inventory=False):
    if value is None and inventory:
        return None
    if not isinstance(value, dict):
        raise Denied('Choose an accepted project revision')
    exact(value, ('project', 'revision') if inventory else ('project', 'revision', 'book'))
    project = identifier(value['project'])
    source = dict(project=project, revision=project_revision(project, value['revision']))
    if not inventory:
        source['book'] = tender_text(value['book'], 160)
    return Jsonb(source)


def regional_ids(value, minimum, maximum):
    if not isinstance(value, list) or not minimum <= len(value) <= maximum:
        raise Denied('Choose reports for the consolidation')
    return [UUID(identifier(item)) for item in value]


def regional_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for regional reporting')
    operation = request['operation']
    fields = REGIONAL_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    if operation == 'regional-dashboard':
        values = ()
    elif operation == 'regional-issue-local':
        values = (*(UUID(identifier(request[key])) for key in ('id', 'business', 'scope')),
                  tender_text(request['title'], 120), external_fx_day(request['starts']),
                  external_fx_day(request['through']), regional_source(request['accounting']),
                  regional_source(request['inventory'], inventory=True))
    elif operation == 'regional-issue-group':
        values = (UUID(identifier(request['id'])), tender_text(request['title'], 120),
                  tender_text(request['currency'], 3), regional_ids(request['locals'], 2, 24),
                  regional_ids(request['rates'], 0, 24), regional_ids(request['trades'], 0, 48))
    else:
        values = tuple(UUID(identifier(request[field])) for field in fields)
    return signed_accounting_result(store, principal, operation, values, operation.startswith('regional-issue-'))


def owner_packet_request(store, principal, request):
    if principal.kind != 'registered':
        raise Denied('Sign in for owner packets')
    operation = request['operation']
    fields = OWNER_PACKET_FIELDS[operation]
    exact(request, ('resource', 'operation', *fields))
    writing = operation == 'owner-packet-issue'
    if writing:
        owner = request['owner']
        if not isinstance(owner, str) or not owner.startswith('user:'):
            raise Denied('Choose a registered company owner')
        identifier(owner.removeprefix('user:'))
        project = identifier(request['project'])
        values = (UUID(identifier(request['id'])), UUID(identifier(request['business'])), UUID(project),
                  project_revision(project, request['revision']), tender_text(request['book'], 160), owner,
                  tender_text(request['title'], 120), external_fx_day(request['starts']), external_fx_day(request['through']),
                  None if request['property'] is None else tender_text(request['property'], 160))
    else:
        values = tuple(UUID(identifier(request[field])) for field in fields)
    return signed_accounting_result(store, principal, operation, values, writing)


def signed_accounting_result(store, principal, operation, values, writing):
    transaction = store.mutation if writing else store.tree
    command = operation.replace('-', '_')
    placeholders = ','.join('%s' for _ in values)
    with transaction(principal) as db:
        try:
            result, = db.execute(f'SELECT webos_accounting.{command}({placeholders})', values).fetchone()
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text=error.diag.message_primary) from error
        except psycopg.errors.InvalidParameterValue as error:
            raise web.HTTPBadRequest(text=error.diag.message_primary) from error
        except psycopg.Error as error:
            if error.sqlstate == 'WF409':
                raise web.HTTPConflict(text=error.diag.message_primary) from error
            raise
    return result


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
    if op == 'team-list' or op in TEAM_CATALOG_FIELDS:
        try:
            return dispatch_project(store, principal, request, app='accounting', catalog_projects=True)
        except psycopg.errors.InsufficientPrivilege as error:
            raise web.HTTPForbidden(text=error.diag.message_primary) from error
    if op in PROJECT_FIELDS:
        return project_request(store, principal, request)
    if op in BUDGET_FIELDS:
        return budget_request(store, principal, request)
    if op in TENDER_FIELDS:
        return tender_request(store, principal, request)
    if op in SHARED_FIELDS:
        return shared_request(store, principal, request)
    if op in RESTRICTED_FIELDS:
        return restricted_request(store, principal, request)
    if op in EXTERNAL_FX_FIELDS:
        return external_fx_request(store, principal, request)
    if op in CUSTODY_FIELDS:
        return custody_request(store, principal, request)
    if op in COMMERCIAL_LOAN_FIELDS:
        return commercial_loan_request(store, principal, request)
    if op in INTERCOMPANY_FIELDS:
        return intercompany_request(store, principal, request)
    if op in FORECAST_FIELDS:
        return forecast_request(store, principal, request)
    if op in REGIONAL_FIELDS:
        return regional_request(store, principal, request)
    if op in OWNER_PACKET_FIELDS:
        return owner_packet_request(store, principal, request)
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
