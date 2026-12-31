"""Each account's synced app settings. Encrypted on the user's devices: here they're only bytes with a revision."""
import json
import re
import time

from fastapi import HTTPException

# A device sends its files before the settings that name them, so new ones nothing names yet are left alone.
UNNAMED_SECONDS = 86400


class Vaults:
    LARGEST_SETTINGS = 4 * 1024 * 1024
    LARGEST_FILE = 24 * 1024 * 1024
    LARGEST_TOTAL = 128 * 1024 * 1024
    MOST_FILES = 300

    def __init__(self, store):
        self.store = store

    @staticmethod
    def identifier(value):
        if not isinstance(value, str) or not re.fullmatch('[0-9a-f]{32,64}', value):
            raise HTTPException(400, 'Invalid identifier')
        return value

    def state(self, owner):
        with self.store.connect() as db:
            row = db.execute('SELECT id,revision,updated FROM vaults WHERE owner=?', (owner,)).fetchone()
        # With the hub's time, as the devices' own clocks can differ.
        return {'id': row['id'] if row else None, 'revision': row['revision'] if row else 0, 'time': time.time()}

    def read(self, owner):
        with self.store.connect() as db:
            row = db.execute('SELECT * FROM vaults WHERE owner=?', (owner,)).fetchone()
        if not row:
            raise HTTPException(404, 'No settings are synced yet')
        return row['id'], row['revision'], bytes(row['payload'])

    def write(self, owner, vault, base, payload, files):
        """Saves the settings if they're still at revision [base]; otherwise the device has to merge first.

        A new [vault] (another password) replaces the old one and its files, also only from [base]."""
        vault = self.identifier(vault)
        files = [self.identifier(name) for name in files]
        if not payload or len(payload) > self.LARGEST_SETTINGS or len(files) > self.MOST_FILES:
            raise HTTPException(413, 'The settings are too large')
        now = time.time()
        with self.store.lock, self.store.connect() as db:
            row = db.execute('SELECT id,revision FROM vaults WHERE owner=?', (owner,)).fetchone()
            revision = row['revision'] if row else 0
            if revision != base:
                raise HTTPException(409, 'Another device changed the settings first')
            present = {each[0] for each in db.execute('SELECT name FROM vault_files WHERE owner=? AND vault=?', (owner, vault))}
            if not set(files) <= present:
                raise HTTPException(409, 'A file is missing')
            # By the clock, so that a number is never used twice: not after restoring a backup of the hub, which would
            # hide what was saved since from the devices, nor after deleting the settings.
            revision = max(revision + 1, int(now * 1000))
            db.execute('INSERT OR REPLACE INTO vaults VALUES(?,?,?,?,?,?)', (owner, vault, revision, payload, now,
                json.dumps(files)))
            db.execute('DELETE FROM vault_files WHERE owner=? AND vault<>?', (owner, vault))
            self.drop_unnamed(db, owner)
        return {'id': vault, 'revision': revision}

    @staticmethod
    def drop_unnamed(db, owner):
        row = db.execute('SELECT id,files FROM vaults WHERE owner=?', (owner,)).fetchone()
        named = {(row['id'], name) for name in json.loads(row['files'])} if row else set()
        old = db.execute('SELECT vault,name FROM vault_files WHERE owner=? AND added<?', (owner, time.time() - UNNAMED_SECONDS))
        for vault, name in [tuple(each) for each in old]:
            if (vault, name) not in named:
                db.execute('DELETE FROM vault_files WHERE owner=? AND vault=? AND name=?', (owner, vault, name))

    def names(self, owner, vault):
        with self.store.connect() as db:
            return [row[0] for row in db.execute('SELECT name FROM vault_files WHERE owner=? AND vault=?',
                (owner, self.identifier(vault)))]

    def read_file(self, owner, vault, name):
        with self.store.connect() as db:
            row = db.execute('SELECT payload FROM vault_files WHERE owner=? AND vault=? AND name=?',
                (owner, self.identifier(vault), self.identifier(name))).fetchone()
        if not row:
            raise HTTPException(404, 'This file is no longer synced')
        return bytes(row[0])

    def write_file(self, owner, vault, name, payload):
        vault, name = self.identifier(vault), self.identifier(name)
        if not payload or len(payload) > self.LARGEST_FILE:
            raise HTTPException(413, 'The file is too large')
        with self.store.lock, self.store.connect() as db:
            self.drop_unnamed(db, owner)
            # Those of the last password stay until the new settings are complete, and don't count for them.
            used, count, everything = db.execute('SELECT COALESCE(SUM(CASE WHEN vault=? THEN LENGTH(payload) END),0),'
                'COALESCE(SUM(vault=?),0),COALESCE(SUM(LENGTH(payload)),0) FROM vault_files '
                'WHERE owner=? AND NOT (vault=? AND name=?)', (vault, vault, owner, vault, name)).fetchone()
            if (used + len(payload) > self.LARGEST_TOTAL or count >= 2 * self.MOST_FILES
                    or everything + len(payload) > 2 * self.LARGEST_TOTAL):
                raise HTTPException(413, 'There is no more room for synced files')
            db.execute('INSERT OR REPLACE INTO vault_files VALUES(?,?,?,?,?)', (owner, vault, name, payload, time.time()))
        return {'saved': True}

    def delete(self, owner):
        with self.store.lock, self.store.connect() as db:
            db.execute('DELETE FROM vaults WHERE owner=?', (owner,))
            db.execute('DELETE FROM vault_files WHERE owner=?', (owner,))
        return {'deleted': True}
