"""Read the authenticated owner's accepted Accounting book through Files."""


def read_native_project(db, names, item, ordinal):
    model, = db.execute('SELECT webos_accounting.open_native(%s,%s,%s)', (names, item, ordinal)).fetchone()
    return model
