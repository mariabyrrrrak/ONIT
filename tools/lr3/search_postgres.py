"""Real DB regression inside app; only a session-local temporary table is written."""
import html
from unittest.mock import patch

import psycopg
import main

with psycopg.connect(main.DATABASE_URL) as conn:
    conn.execute('CREATE TEMP TABLE messages (text TEXT NOT NULL)')
    for text in ['привет лаборатория', 'другая строка', '<script>alert(1)</script>']:
        conn.execute('INSERT INTO messages (text) VALUES (%s)', (text,))

    class SameRealConnection:
        # Not a mock DB: pins endpoint to the session owning pg_temp.messages.
        def __enter__(self):
            return conn

        def __exit__(self, *args):
            pass

    with patch.object(main.psycopg, 'connect', lambda url: SameRealConnection()):
        assert main.search('привет').count('<li>') == 1
        assert main.search("' OR '1'='1").count('<li>') == 0
        xss = '<script>alert(1)</script>'
        result = main.search(xss)
        assert xss not in result and result.count(html.escape(xss)) == 2
    print('REAL_POSTGRES_PASS: normal=1 SQLi=0 XSS escaped in query and rows; pg_temp only')
